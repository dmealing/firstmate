#!/usr/bin/env bash
# Tests for opt-in Quarterdeck: publishing captain calls from the hold
# tool, settling and syncing them, the hold tool's --needs/--option/park and
# re-ask guard, and the answer listener's return path through the keyed intake.
# The page command is a fake on PATH that keeps its items in one JSON file.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-quarterdeck)
export QUARTERDECK_HOME="$TMP_ROOT/quarterdeck"
export ATTENTION_AXI_HOME="$TMP_ROOT/attention-axi"
export XDG_DATA_HOME="$TMP_ROOT/xdg-data"
export FM_QUARTERDECK_RUNTIME_DIR="$TMP_ROOT/runtime"
export FM_ATTENTION_RUNTIME_DIR="$TMP_ROOT/runtime"
export ATTENTION_AXI_WEB_PORT=1
export QUARTERDECK_WEB_PORT=1
mkdir -p "$XDG_DATA_HOME" "$FM_QUARTERDECK_RUNTIME_DIR" "$TMP_ROOT/user-home"
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

export FM_CAPTAIN_HOLD_NOW=2026-01-02T03:04:05Z
STAMP=20260102030405

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# Install fail-closed tripwires ahead of real system binaries so no code path
# can escape a fixture fakebin to the real Quarterdeck CLIs, shared page server,
# systemd user units, or tailscale. Set HOME after captain-hold-helpers.sh so
# its one-time bd capability probe stays unaffected.
install_guard_bin() {  # <dir> <log-file>
  local dir=$1 log=$2 cmd
  mkdir -p "$dir"
  for cmd in firstmate-quarterdeck attention-axi firstmate-quarterdeck-web \
    attention-axi-web systemctl tailscale; do
    {
      printf '#!/usr/bin/env bash\n'
      printf 'printf '\''%%s %%s\\n'\'' %q "$*" >> %q\n' "$cmd" "$log"
      printf 'printf '\''quarterdeck test isolation guard: blocked real %%s %%s\\n'\'' %q "$*" >&2\n' "$cmd"
      printf 'exit 99\n'
    } > "$dir/$cmd"
    chmod +x "$dir/$cmd"
  done
}

# Fail when any guard tripwire fired or anything was written to any external
# sink outside <quarterdeck-home> (such as ATTENTION_AXI_HOME, XDG_DATA_HOME,
# or HOME).
check_no_writes_outside_quarterdeck_home() {  # <qd-home> <guard-log> <outside-dir>...
  local qd_home=$1 guard_log=$2 dir found
  shift 2
  if [ -s "$guard_log" ]; then
    printf 'real quarterdeck/server command reached outside fakebin:\n%s\n' "$(cat "$guard_log")" >&2
    return 1
  fi
  for dir in "$@"; do
    [ -e "$dir" ] || continue
    found=$(find "$dir" -mindepth 1 ! -path "$qd_home" ! -path "$qd_home/*" -print 2>/dev/null)
    if [ -n "$found" ]; then
      printf 'unexpected write outside QUARTERDECK_HOME (%s):\n%s\n' "$qd_home" "$found" >&2
      return 1
    fi
  done
  return 0
}

export HOME="$TMP_ROOT/user-home"
GUARD_BIN="$TMP_ROOT/guardbin"
GUARD_LOG="$TMP_ROOT/guard-hits.log"
install_guard_bin "$GUARD_BIN" "$GUARD_LOG"
export PATH="$GUARD_BIN:$PATH"

# The fake page command. FAKE_QUARTERDECK_CAPS lists the optional features its
# help declares (action, actions, priority-actions, snooze, raised-at, topic, wait,
# response, result-text); every call is logged. Like the real command, it refuses a
# standard answer its help omits. A result-text command requires --text and
# refuses a positional result line, like the current real one; a result
# command without it takes the line positionally, like an older one.
write_fake_page() {  # <home>
  local home=$1
  cat > "$home/fakebin/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
store=${FAKE_QUARTERDECK_STORE:?}
log=${FAKE_QUARTERDECK_LOG:?}
printf '%s\n' "$*" >> "$log"
[ -f "$store" ] || printf '[]\n' > "$store"
caps=" ${FAKE_QUARTERDECK_CAPS:-} "
cmd=${1:-}
shift || true
offered='backlog, someday, recheck'
case "$caps" in *" priority-actions "*) offered="$offered, now, next, drop" ;; esac
case "$caps" in *" already-done "*) offered="$offered, already_done" ;; esac
case "$cmd ${1:-}" in
  "add --help")
    printf 'flags:\n'
    case "$caps" in *" action "*) printf '  --kind <v>  question, action, or info\n' ;; *) printf '  --kind <v>  question or info\n' ;; esac
    case "$caps" in *" actions "*) printf '  --action <v>  a structured action button (%s); repeat for several\n' "$offered" ;; esac
    case "$caps" in *" snooze "*) printf '  --snoozed-until <v>  date\n' ;; esac
    case "$caps" in *" documents "*) printf '  --document <v>  <type>:<label>=<path or URL>\n' ;; esac
    case "$caps" in *" raised-at "*) printf '  --raised-at <v>  ISO-8601 timestamp\n' ;; esac
    case "$caps" in *" topic "*) printf '  --topic <v>  short id\n  --topic-title <v>  plain title\n' ;; esac
    exit 0 ;;
  "wait --help") case "$caps" in *" wait "*) exit 0 ;; *) exit 2 ;; esac ;;
  "ack --help")
    printf 'usage: ack <key>\n'
    case "$caps" in *" response "*) printf '  --response <id>  the response being acknowledged\n' ;; esac
    exit 0 ;;
  "result --help")
    case "$caps" in *" response "*) ;; *) exit 2 ;; esac
    case "$caps" in *" result-text "*) printf '  --text <v>  the result line (required)\n' ;; esac
    printf '  --response <id>\n'
    exit 0 ;;
  "resolve --help")
    printf 'usage: firstmate-quarterdeck resolve <key>\n'
    case "$caps" in *" resolve-reason "*)
      printf '  --reason <v>  why the item was closed\n'
      printf '  --by <v>      who closed the item\n'
    ;; esac
    case "$caps" in *" resolve-decision "*)
      printf '  --decision <v>  what was decided when closing\n'
    ;; esac
    exit 0 ;;
esac
save() { printf '%s\n' "$1" > "$store.tmp" && mv "$store.tmp" "$store"; }
case "$cmd" in
  add)
    key=$1; shift
    item=$(jq -c --arg k "$key" '[.[] | select(.key == $k)][0] // {key:$k,status:"open",acknowledged:false,answer:null,options:[],links:[],actions:[]}' "$store")
    seen=' '
    while [ "$#" -gt 0 ]; do
      # A repeated flag replaces the field; an omitted one is kept.
      case "$1" in
        --option|--link|--action|--document)
          case "$seen" in *" $1 "*) ;; *) seen="$seen$1 "; item=$(jq -c --arg f "${1#--}s" '.[$f] = []' <<<"$item") ;; esac ;;
      esac
      case "$1" in
        --body) if [ "$2" = - ]; then v=$(cat); else v=$2; fi; item=$(jq -c --arg v "$v" '.body = $v' <<<"$item"); shift 2 ;;
        --option) item=$(jq -c --arg v "$2" '.options += [$v]' <<<"$item"); shift 2 ;;
        --link) item=$(jq -c --arg v "$2" '.links += [{url:$v}]' <<<"$item"); shift 2 ;;
        --action)
          case ", $offered," in *", $2,"*) ;; *) echo "bad --action \"$2\": use $offered" >&2; exit 2 ;; esac
          item=$(jq -c --arg v "$2" '.actions += [$v]' <<<"$item"); shift 2 ;;
        --document)
          case "$caps" in *" documents "*) ;; *) echo "unknown flag --document" >&2; exit 2 ;; esac
          item=$(jq -c --arg v "$2" '.documents += [$v]' <<<"$item"); shift 2 ;;
        --snoozed-until) item=$(jq -c --arg v "$2" '.snoozedUntil = $v | .snoozedBy = "session" | .snoozeAcknowledged = true' <<<"$item"); shift 2 ;;
        --raised-at)
          case "$caps" in *" raised-at "*) ;; *) echo "unknown flag --raised-at" >&2; exit 2 ;; esac
          item=$(jq -c --arg v "$2" '.raisedAt = $v' <<<"$item"); shift 2 ;;
        --topic|--topic-title)
          case "$caps" in *" topic "*) ;; *) echo "unknown flag $1" >&2; exit 2 ;; esac
          f=topic; [ "$1" = --topic ] || f=topicTitle
          item=$(jq -c --arg f "$f" --arg v "$2" 'if $v == "" then del(.[$f]) else .[$f] = $v end' <<<"$item"); shift 2 ;;
        --kind|--session|--label|--title)
          f=${1#--}; [ "$f" = label ] && f=sessionLabel
          item=$(jq -c --arg f "$f" --arg v "$2" '.[$f] = $v' <<<"$item"); shift 2 ;;
        --json) shift ;;
        *) echo "unknown flag $1" >&2; exit 2 ;;
      esac
    done
    save "$(jq -c --arg k "$key" --argjson it "$item" '[.[] | select(.key != $k)] + [$it]' "$store")"
    ;;
  show)
    item=$(jq -c --arg k "$1" '[.[] | select(.key == $k)][0] // empty' "$store")
    [ -n "$item" ] || { echo "error: no item with key $1"; exit 1; }
    jq -cn --argjson it "$item" '{item:$it}' ;;
  list)
    session=''; status=open
    while [ "$#" -gt 0 ]; do
      case "$1" in --session) session=$2; shift 2 ;; --status) status=$2; shift 2 ;; *) shift ;; esac
    done
    case "$caps,$status," in
      *" snooze "*) ;;
      *,snoozed,*) echo 'bad --status "snoozed": use open, answered, closed or all' >&2; exit 2 ;;
    esac
    if [ -n "${FAKE_QUARTERDECK_ARRIVES_IN_WAIT:-}" ] && ! grep -q '^wait --session ' "$log"; then
      printf '{"count":0,"total":0,"items":[]}\n'
      exit 0
    fi
    jq -c --arg s "$session" --arg st "$status" '
      (now | strftime("%Y-%m-%d")) as $today
      | [.[] | select($s == "" or .session == $s)
           | select($st == "all" or ((if .status == "open" and (.snoozedUntil // "") > $today then "snoozed" else .status end)
               as $x | $st | split(",") | index($x)))]
      | {count:length,total:length,items:.}' "$store" ;;
  wait)
    case "$caps" in *" wait "*) ;; *) echo "unknown command wait" >&2; exit 2 ;; esac
    session=''
    while [ "$#" -gt 0 ]; do
      case "$1" in --session) session=$2; shift 2 ;; --timeout) shift 2 ;; --json) shift ;; *) shift ;; esac
    done
    jq -c --arg s "$session" '
      [ .[] | select($s == "" or .session == $s) ] | sort_by(.key)
      | [ .[] |
          (if .answer != null and (.acknowledged // false) != true then
             {trigger:"answer", key:.key, session:.session, kind:(.kind // "question"), title:(.title // ""),
              responseId:(.answeredAt // .responseId // ""), answer:.answer, item:.}
             + (if .answerAction != null then {action:.answerAction} else {} end)
             + (if .answeredAt != null then {answeredAt:.answeredAt} else {} end)
           else empty end),
          (if .status == "open" and .snoozedUntil != null and .snoozedBy == "human" and (.snoozeAcknowledged // false) != true then
             {trigger:"snooze", key:.key, session:.session, kind:(.kind // "question"), title:(.title // ""),
              responseId:(.snoozedAt // .responseId // ""), until:.snoozedUntil, item:.}
             + (if .snoozedAt != null then {snoozedAt:.snoozedAt} else {} end)
           else empty end),
          (if .status != "closed" and .recheckRequestedAt != null and (.recheckAcknowledged // false) != true then
             {trigger:"recheck", key:.key, session:.session, kind:(.kind // "question"), title:(.title // ""),
              responseId:(.recheckRequestedAt // .responseId // ""), action:"recheck",
              recheckRequestedAt:.recheckRequestedAt, item:.}
             + (if .recheckText != null then {text:.recheckText} else {} end)
           else empty end),
          (if .status == "open" and .reopenedAt != null and (.reopenedAcknowledged // false) != true then
             {trigger:"reopen", key:.key, session:.session, kind:(.kind // "question"), title:(.title // ""),
              responseId:(.reopenedAt // .responseId // ""),
              text:(.reopenedText // "The captain asked to reopen this question."),
              reopenedAt:.reopenedAt, item:.}
           else empty end)
        ]
      | {session:$s, timedOut:(length == 0), events:.}' "$store" ;;
  answer)
    k=$1; a=$2; shift 2
    act=${FAKE_QUARTERDECK_ACTION:-}
    while [ "$#" -gt 0 ]; do
      case "$1" in --action) act=$2; shift 2 ;; --json) shift ;; *) shift ;; esac
    done
    resp=''
    has_wait=0
    case "$caps" in *" response "*) resp="resp-$RANDOM" ;; esac
    case "$caps" in *" wait "*) has_wait=1 ;; esac
    save "$(jq -c --arg k "$k" --arg a "$a" --arg resp "$resp" --arg act "$act" --arg now_override "${FAKE_QUARTERDECK_NOW:-}" --argjson has_wait "$has_wait" '
      map(if .key == $k then
            (if $now_override != "" then $now_override else (now | todate) end) as $ts
            | if $act == "recheck" and $has_wait == 1 then
                .answerAction = "recheck"
                | .recheckRequestedAt = $ts
                | .recheckText = $a
                | .recheckAcknowledged = false
                | .responseId = $ts
              else
                .status = "answered" | .answer = $a | .acknowledged = false
                | (if $has_wait == 1 then .responseId = $ts elif $resp != "" then .responseId = $resp else . end)
                | .answeredAt = $ts
                | (if $act != "" then .answerAction = $act else del(.answerAction) end)
              end
          else . end)' "$store")" ;;
  snooze)
    resp=''
    has_wait=0
    case "$caps" in *" response "*) resp="resp-$RANDOM" ;; esac
    case "$caps" in *" wait "*) has_wait=1 ;; esac
    save "$(jq -c --arg k "$1" --arg u "$3" --arg resp "$resp" --arg now_override "${FAKE_QUARTERDECK_NOW:-}" --argjson has_wait "$has_wait" '
      map(if .key == $k then
            (if $now_override != "" then $now_override else (now | todate) end) as $ts
            | .snoozedUntil = $u | .snoozedBy = "human" | .snoozedAt = $ts | .snoozeAcknowledged = false
            | (if $has_wait == 1 then .responseId = $ts elif $resp != "" then .responseId = $resp else . end)
          else . end)' "$store")" ;;
  ack)
    k=$1; r=''
    [ "${2:-}" != --response ] || r=${3:-}
    has_wait=0
    case "$caps" in *" wait "*) has_wait=1 ;; esac
    save "$(jq -c --arg k "$k" --arg r "$r" --argjson has_wait "$has_wait" 'map(if .key == $k then
      (if $r != "" then .ackedResponse = $r else . end)
      | (if $r == "" or (.answer != null and ($r == .answeredAt or ($has_wait == 0 and $r == .responseId))) then .acknowledged = true else . end)
      | (if .snoozedBy == "human" and ($r == "" or $r == .snoozedAt) then .snoozeAcknowledged = true else . end)
      | (if .recheckRequestedAt != null and ($r == "" or $r == .recheckRequestedAt) then .recheckAcknowledged = true else . end)
      | (if .reopenedAt != null and ($r == "" or $r == .reopenedAt) then .reopenedAcknowledged = true else . end)
      else . end)' "$store")" ;;
  reopen)
    k=$1; shift
    txt=${1:-}
    save "$(jq -c --arg k "$k" --arg t "$txt" --arg now_override "${FAKE_QUARTERDECK_NOW:-}" '
      map(if .key == $k then
            (if $now_override != "" then $now_override else (now | todate) end) as $ts
            | .status = "open"
            | .reopenedAt = $ts
            | (if $t != "" then .reopenedText = $t else del(.reopenedText) end)
            | .reopenedAcknowledged = false
            | .responseId = $ts
            | del(.closedUnanswered, .dismissedAt)
          else . end)' "$store")" ;;
  result)
    case "$caps" in *" response "*) ;; *) echo "unknown command result" >&2; exit 2 ;; esac
    k=$1; shift; r=''; t=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --response)
          [ "$#" -ge 2 ] || { echo "error: --response requires a value" >&2; exit 2; }
          r=$2; shift 2 ;;
        --text)
          case "$caps" in *" result-text "*) ;; *) echo "error: unknown flag --text for 'result'" >&2; exit 2 ;; esac
          [ "$#" -ge 2 ] || { echo "error: --text requires a value" >&2; exit 2; }
          t=$2; shift 2 ;;
        --*) echo "error: unknown flag $1 for 'result'" >&2; exit 2 ;;
        *)
          case "$caps" in
            *" result-text "*) echo "error: unexpected argument \"$1\" for 'result'" >&2; exit 2 ;;
          esac
          [ -z "$t" ] || { echo "error: unexpected argument \"$1\" for 'result'" >&2; exit 2; }
          t=$1; shift ;;
      esac
    done
    case "$caps" in
      *" result-text "*) [ -n "$t" ] || { echo "error: --text is required for 'result'" >&2; exit 2; } ;;
    esac
    save "$(jq -c --arg k "$k" --arg r "$r" --arg l "$t" 'map(if .key == $k then .result = $l
      | (if $r != "" then .resultResponse = $r else . end) else . end)' "$store")" ;;
  resolve)
    k=$1; shift
    r=''; by=''; dec=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --reason)
          case "$caps" in *" resolve-reason "*) ;; *) echo "error: unknown flag --reason for 'resolve'" >&2; exit 2 ;; esac
          r=$2; shift 2 ;;
        --by)
          case "$caps" in *" resolve-reason "*) ;; *) echo "error: unknown flag --by for 'resolve'" >&2; exit 2 ;; esac
          by=$2; shift 2 ;;
        --decision)
          case "$caps" in *" resolve-decision "*) ;; *) echo "error: unknown flag --decision for 'resolve'" >&2; exit 2 ;; esac
          dec=$2; shift 2 ;;
        *) echo "error: unknown flag $1 for 'resolve'" >&2; exit 2 ;;
      esac
    done
    case "$caps" in
      *" resolve-reason "*)
        if jq -e --arg k "$k" \
          'any(.[]; .key == $k and ((.kind // "question") == "question" or .kind == "action") and .status != "answered" and ((.answer // "") == ""))' \
          "$store" >/dev/null 2>&1; then
          if [ -z "$r" ] || [ -z "$by" ]; then
            echo "error: resolving an unanswered question or action requires both --reason and --by" >&2
            exit 2
          fi
        fi ;;
    esac
    save "$(jq -c --arg k "$k" --arg r "$r" --arg b "$by" --arg d "$dec" 'map(if .key == $k then
      .status = "closed"
      | .closedBy = (if $b != "" then $b else "session" end)
      | (if $r != "" then .closeReason = $r else . end)
      | (if $d != "" then .closedDecision = $d else del(.closedDecision) end)
      else . end)' "$store")" ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  ln -sf firstmate-quarterdeck "$home/fakebin/attention-axi"
  cat > "$home/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 3
SH
  cat > "$home/fakebin/firstmate-quarterdeck-web" <<'SH'
#!/usr/bin/env bash
exit 127
SH
  cp "$home/fakebin/firstmate-quarterdeck-web" "$home/fakebin/attention-axi-web"
  cat > "$home/fakebin/tailscale" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/systemctl" "$home/fakebin/firstmate-quarterdeck-web" \
    "$home/fakebin/attention-axi-web" "$home/fakebin/tailscale"
}

page_home() {  # <name> [flag-file-lines]
  local home
  home=$(make_home "$1")
  write_fake_page "$home"
  if [ "$#" -ge 2 ]; then
    printf '%s\n' "$2" > "$home/config/quarterdeck"
  else
    printf 'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\n' > "$home/config/quarterdeck"
  fi
  printf '%s\n' "$home"
}

# Each fixture home gets its own ledger, so homes that share the id testhome do
# not refuse one another; SHARED_LEDGER puts several homes on one.
page_env() {  # <home> <cmd...>
  local home=$1
  shift
  QUARTERDECK_HOME="${SHARED_LEDGER:-$home/ledger}" FAKE_QUARTERDECK_STORE="$home/page.json" FAKE_QUARTERDECK_LOG="$home/page.log" \
    FM_QUARTERDECK_CLI_TIMEOUT=10 "$@"
}

captain() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" run_captain "$home" "$@"
}

quarterdeck() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-quarterdeck.sh" "$@"
}

# The item's body ends with exactly one result line, the given one.
assert_result_key() {  # <home> <key> <line>
  local body
  body=$(jq -r '.body' <<<"$(page_item "$1" "$2")")
  [ "$(tail -n 1 <<<"$body")" = "Result: $3" ] || fail "the $2 item does not end with its result: $body"
  [ "$(grep -c '^Result: ' <<<"$body")" = 1 ] || fail "the $2 item carries more than one result line: $body"
}

assert_result() {  # <home> <task> <line>
  assert_result_key "$1" "fm:testhome:$2:1:$STAMP" "$3"
}

page_item() {  # <home> <key>
  jq -c --arg k "$2" '[.[] | select(.key == $k)][0] // empty' "$1/page.json" 2>/dev/null
}

page_cli() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" "$home/fakebin/firstmate-quarterdeck" "$@" >/dev/null
}

ready_ids_in() {  # <home>
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" FM_DATA_OVERRIDE="$1/data" "$ROOT/bin/fm-tasks-axi.sh" ready \
    | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); printf "%s ", $0; next } { r = 0 }'
}

test_now_and_next_update_explicit_queue_order() {
  local home task out
  home=$(page_home queue-order-priority)
  for task in q-a q-b; do
    (cd "$home" && tasks-axi add "$task" "Queued $task" --kind ship --repo sample) >/dev/null || fail "add $task"
  done
  for task in call-now call-next; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null || fail "add $task"
    captain "$home" hold "$task" --reason "captain must decide on $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold $task"
  done
  printf 'q-b\nq-a\n' > "$home/data/queue-order"

  # Do it now moves call-now to position 1 ahead of the existing explicit order.
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'call-now\nq-b\nq-a' "$(cat "$home/data/queue-order")" "Do it now did not move to position 1"
  [ "$(ready_ids_in "$home")" = "call-now q-b q-a " ] || fail "ready did not put Do it now first: $(ready_ids_in "$home")"

  # Next lands right after leading priority-0 work (position 2), ahead of q-b and q-a.
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer "fm:testhome:call-next:1:$STAMP" "Next"
  rm -f "$home/once.done"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'call-now\ncall-next\nq-b\nq-a' "$(cat "$home/data/queue-order")" "Next did not land after leading Do it now"
  [ "$(ready_ids_in "$home")" = "call-now call-next q-b q-a " ] \
    || fail "ready did not put Next right after Do it now: $(ready_ids_in "$home")"

  # A later explicit reorder via fm-settings.sh beats the earlier priority 0.
  printf 'q-a\ncall-next\ncall-now\nq-b\n' \
    | FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      "$ROOT/bin/fm-settings.sh" set queue-order - --actor quarterdeck >/dev/null \
    || fail "fm-settings.sh set queue-order failed"
  [ "$(ready_ids_in "$home")" = "q-a call-next call-now q-b " ] \
    || fail "explicit reorder did not override earlier Do it now priority: $(ready_ids_in "$home")"

  # With no data/queue-order yet, Next preserves an existing manual priority-0 item ahead of itself.
  home=$(page_home queue-order-manual-p0)
  (cd "$home" && tasks-axi add manual-p0 "Urgent" --kind ship --repo sample \
    && tasks-axi update manual-p0 --priority 0 \
    && tasks-axi add plain-q "Normal" --kind ship --repo sample \
    && tasks-axi add call-next "Next item" --kind ship --repo sample) >/dev/null || fail "seed manual-p0"
  captain "$home" hold call-next --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-next"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer "fm:testhome:call-next:1:$STAMP" "Next"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'manual-p0\ncall-next' "$(cat "$home/data/queue-order")" "Next jumped ahead of an existing priority-0 task"
  [ "$(ready_ids_in "$home")" = "manual-p0 call-next plain-q " ] \
    || fail "ready order with manual-p0 and Next wrong: $(ready_ids_in "$home")"

  # A refused Do it now (while away) never touches an existing data/queue-order.
  home=$(page_home queue-order-refused-away)
  (cd "$home" && tasks-axi add q-a "Queued A" --kind ship --repo sample \
    && tasks-axi add call-now "Held now" --kind ship --repo sample) >/dev/null || fail "seed away"
  printf 'q-a\n' > "$home/data/queue-order"
  captain "$home" hold call-now --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-now"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "q-a" "$(cat "$home/data/queue-order")" "refused Do it now modified data/queue-order"

  # An unwritable/symlink data/queue-order reports the failure and wakes firstmate.
  home=$(page_home queue-order-symlink-fail)
  (cd "$home" && tasks-axi add call-now "Held now" --kind ship --repo sample) >/dev/null || fail "seed symlink"
  ln -s "$home/data/backlog.md" "$home/data/queue-order"
  captain "$home" hold call-now --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-now"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  out=$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:call-now:1:$STAMP")")
  assert_contains "$out" "released, but its queue order could not be updated" "page did not report queue-order failure: $out"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "quarterdeck-queue-order call-now" \
    "firstmate was not woken on queue-order failure"
  assert_equals 0 "$(find "$home/state" -name 'call-now.*.rec' | wc -l | tr -d ' ')" \
    "the released call's card was not retired after the queue-order failure"
  pass "Do it now and Next update data/queue-order coherently, respect later explicit reorders, and report update failures"
}

test_flag_absent_touches_nothing() {
  local home
  home=$(make_home flag-off)
  write_fake_page "$home"
  captain "$home" hold off-call --title "Off call" --reason "captain must decide" --repo sample \
    --needs action --option yes >/dev/null || fail "hold failed with the page off"
  [ ! -e "$home/page.log" ] || fail "the page command ran with the flag absent: $(cat "$home/page.log")"
  [ ! -e "$home/state/quarterdeck" ] || fail "quarterdeck state was written with the flag absent"
  [ -z "$(quarterdeck "$home" url)" ] || fail "url printed a link with the flag absent"
  pass "with the flag absent the hold path never reaches the page"
}

test_hold_publishes_an_item_with_context() {
  local home item body
  home=$(page_home publish)
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick north or south" \
    --repo sample --option "north => faster, costs more" --option south --recommend north >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi add later-step "Ship the widget" --kind ship --repo sample --blocked-by pick-route) >/dev/null \
    || fail "could not add the blocked task"
  quarterdeck "$home" sync || fail "sync failed"
  item=$(page_item "$home" fm:testhome:pick-route:1:$STAMP)
  [ -n "$item" ] || fail "no item was published: $(cat "$home/page.json" 2>/dev/null)"
  [ "$(jq -r '.session' <<<"$item")" = testhome ] || fail "wrong session: $item"
  [ "$(jq -r '.sessionLabel' <<<"$item")" = "Test home" ] || fail "wrong label: $item"
  [ "$(jq -r '.kind' <<<"$item")" = question ] || fail "wrong kind: $item"
  [ "$(jq -c '.options' <<<"$item")" = '["north","south"]' ] || fail "options lost or kept consequences: $item"
  body=$(jq -r '.body' <<<"$item")
  assert_contains "$body" "captain must pick north or south" "the body lost the question"
  assert_contains "$body" "Context" "the body has no context block"
  assert_contains "$body" "Estate: Test home; project: sample" "the context lost the estate and project"
  assert_contains "$body" "Task: pick-route - Pick a route" "the context lost the task"
  assert_contains "$body" "- north: faster, costs more" "the context lost the option consequence"
  assert_contains "$body" "Waiting since: " "the context lost the waiting date"
  assert_contains "$body" "- later-step (Ship the widget)" "the context does not name the task this call blocks"
  pass "a hold publishes one keyed item with options and a structured context block"
}

test_documents_reach_the_page_and_stay() {
  local home key picture out
  home=$(page_home documents)
  key="fm:testhome:pick-look:1:$STAMP"
  mkdir -p "$home/data/pick-look"
  picture="$home/data/pick-look/a.png"
  : > "$picture"
  export FAKE_QUARTERDECK_CAPS="documents"
  captain "$home" hold pick-look --title "Pick a look" --reason "Which look?" --option A --option B --recommend A \
    --document "image:Look A=$picture" --document "webpage:Live=https://example.test/b.png" >/dev/null || fail "hold failed"
  out=$(jq -c .documents <<<"$(page_item "$home" "$key")")
  assert_equals "[\"image:Look A=$picture\",\"webpage:Live=https://example.test/b.png\"]" "$out" "the documents did not reach the item"
  captain "$home" hold pick-look --reason "Which look is best?" >/dev/null || fail "repeating the hold failed"
  assert_equals "closed" "$(item_status "$home" "$key")" "changing the question on a repeat hold did not close the old card"
  key="fm:testhome:pick-look:2:$STAMP"
  assert_equals "$out" "$(jq -c .documents <<<"$(page_item "$home" "$key")")" "a repeated hold lost its documents"
  printf '[]\n' > "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "$out" "$(jq -c .documents <<<"$(page_item "$home" "$key")")" "a republished item lost its documents"
  export FAKE_QUARTERDECK_CAPS=""
  printf '[]\n' > "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed for a page without documents"
  [ -n "$(page_item "$home" "$key")" ] || fail "a page without documents lost the question"
  pass "a hold's documents reach the page and survive a republish"
}

# The topic and heading of a page item, as `<topic>|<heading>`.
topic_of() {  # <home> <key>
  jq -r '(.topic // "") + "|" + (if .topic then .topicTitle // "" else "" end)' <<<"$(page_item "$1" "$2")"
}

test_questions_from_one_origin_share_a_topic() {
  local home
  home=$(page_home topic)
  export FAKE_QUARTERDECK_CAPS="topic"
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold storage-q1 --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "first hold failed"
  captain "$home" hold storage-q2 --title "Which region?" --reason "Which region?" --origin report-storage --separate-question \
    --option A --option B --recommend A >/dev/null || fail "second hold failed"
  captain "$home" hold storage-q3 --title "Which lunch?" --reason "Which lunch?" --origin report-storage --unrelated \
    --option A --option B --recommend A >/dev/null || fail "unrelated hold failed"
  captain "$home" hold lone-q --title "Which color?" --reason "Which color?" \
    --option A --option B --recommend A >/dev/null || fail "hold without an origin failed"
  captain "$home" hold ghost-q --title "Which name?" --reason "Which name?" --origin gone-report \
    --option A --option B --recommend A >/dev/null || fail "hold with an unlisted origin failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" "first question's topic"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q2:1:$STAMP")" "second question's topic"
  assert_equals "|" "$(topic_of "$home" "fm:testhome:storage-q3:1:$STAMP")" "an unrelated question got a topic"
  assert_equals "|" "$(topic_of "$home" "fm:testhome:lone-q:1:$STAMP")" "a question with no origin got a topic"
  assert_equals "gone-report|Related questions" "$(topic_of "$home" "fm:testhome:ghost-q:1:$STAMP")" "an origin with no title showed its id"
  assert_not_contains "$(jq -r .body <<<"$(page_item "$home" "fm:testhome:storage-q3:1:$STAMP")")" "Captain hold topic" \
    "the unrelated mark leaked into the card"

  # An origin that has left the backlog keeps the heading already shown.
  tasks_in "$home" rm report-storage >/dev/null || fail "could not remove the origin"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" "the heading was lost with its origin"

  # A new question for that same archived origin still joins the topic with
  # the heading the first question was sent with, not the raw origin id.
  captain "$home" hold storage-q4 --title "Which disk?" --reason "Which disk?" --origin report-storage --separate-question \
    --option A --option B --recommend A >/dev/null || fail "fourth hold failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q4:1:$STAMP")" \
    "a new question for an archived origin did not reuse the heading already sent"
  pass "questions from one origin share a topic and a plain heading"
}

test_unrelated_mark_follows_its_question() {
  local home key show
  home=$(page_home topic-mark)
  export FAKE_QUARTERDECK_CAPS="topic"
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold marked --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "hold failed"
  key="fm:testhome:marked:1:$STAMP"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "$key")" "the question had no topic to lose"
  captain "$home" hold marked --reason "Which storage?" --unrelated >/dev/null || fail "marking the open question failed"
  assert_equals "|" "$(topic_of "$home" "$key")" "marking an open question left it on the shared card"
  captain "$home" hold marked --reason "Which storage is best?" >/dev/null || fail "changing the question failed"
  key="fm:testhome:marked:2:$STAMP"
  [ -n "$(page_item "$home" "$key")" ] || fail "the changed question has no card"
  assert_equals "|" "$(topic_of "$home" "$key")" "changing the question lost its mark"

  printf 'Settled by the vendor.\n' > "$home/evidence.txt"
  captain "$home" reconcile close marked --evidence-file "$home/evidence.txt" --by firstmate >/dev/null || fail "close failed"
  printf 'Ask me again.\n' > "$home/words.txt"
  captain "$home" reopen marked --words-file "$home/words.txt" >/dev/null || fail "reopen failed"
  show=$(tasks_in "$home" show marked --full)
  assert_equals 1 "$(grep -o 'Captain hold topic: none' <<<"${show%%Resolution recorded by*}" | wc -l | tr -d ' ')" \
    "reopening the question lost its mark: $show"

  (cd "$home" && tasks-axi unhold marked) >/dev/null || fail "could not unhold"
  captain "$home" hold marked --new-question --reason "Which vendor?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "new hold failed"
  assert_equals "report-storage|Storage design report" \
    "$(jq -r '[.[] | select(.key | startswith("fm:testhome:marked:")) | select(.status == "open")] | last | .topic + "|" + .topicTitle' "$home/page.json")" \
    "a new question kept the old mark"
  pass "the unrelated mark stays with its question and ends with it"
}

test_page_without_topics_still_gets_every_question() {
  local home
  home=$(page_home topic-old)
  export FAKE_QUARTERDECK_CAPS=""
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold storage-q1 --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "first hold failed"
  captain "$home" hold storage-q2 --title "Which region?" --reason "Which region?" --origin report-storage --separate-question \
    --option A --option B --recommend A >/dev/null || fail "second hold failed"
  captain "$home" hold storage-q3 --title "Which lunch?" --reason "Which lunch?" --origin report-storage --unrelated \
    --option A --option B --recommend A >/dev/null || fail "unrelated hold failed"
  assert_equals "Which lunch?,Which region?,Which storage?" \
    "$(jq -r '[.[] | select(.status == "open") | .title] | sort | join(",")' "$home/page.json")" "an older page lost a question"
  assert_no_grep "--topic" "$home/page.log" "an older page was sent a topic"
  export FAKE_QUARTERDECK_CAPS="topic"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" \
    "an upgraded page did not get the topic"
  export FAKE_QUARTERDECK_CAPS=""
  pass "a page without topics still gets every question"
}

test_picture_paths_and_missing_documents_are_refused() {
  local home out named name
  home=$(page_home document-refusals)
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision \
    --reason "Which look, data/pick-look/a.png or b?" 2>&1); then fail "a picture path in the reason was accepted"; fi
  assert_contains "$out" "--document image:a=$home/data/pick-look/a.png" "the refusal does not say what to run"
  named='Pictures and report: data/qd-second-mates-design (option-1-desktop.png, option-1-phone.png, option-2-desktop.png, option-2-phone.png, report.md)'
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "$named" 2>&1); then
    fail "bare picture names in the reason were accepted"
  fi
  assert_contains "$out" "bin/fm-captain-hold.sh hold pick-look --title 'Pick a look' --needs decision --reason '$named'" \
    "the refusal does not repeat the command"
  for name in option-1-desktop option-1-phone option-2-desktop option-2-phone; do
    assert_contains "$out" "--document image:$name=$home/data/pick-look/$name.png" "the refusal does not name $name"
  done
  assert_not_contains "$out" "image:report" "the refusal takes the report for a picture"
  for name in "--option=The first, a.png" "--option=First => looks like a.png" "--recommend=Take a.png"; do
    if captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
      "${name%%=*}" "${name#*=}" >/dev/null 2>&1; then fail "a picture name was accepted in $name"; fi
  done
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "image:Look A=$home/data/absent.png" 2>&1); then fail "a missing document was accepted"; fi
  assert_contains "$out" "does not exist" "the refusal does not say the file is missing"
  if captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "$home/data/absent.png" >/dev/null 2>&1; then fail "a document with no type or label was accepted"; fi
  : > "$home/outside.png"
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "image:Look A=$home/outside.png" 2>&1); then fail "a document outside data/ was accepted"; fi
  assert_contains "$out" "copy it to $home/data/pick-look/" "the refusal does not say where to copy the file"
  ! (cd "$home" && tasks-axi show pick-look) >/dev/null 2>&1 || fail "a refused hold left a task behind"
  captain "$home" hold pick-look --title "Pick a look" --needs decision \
    --option Yes --option No --recommend Yes \
    --reason "Is https://example.test/a,b.png the right look, yes/no?" >/dev/null || fail "a picture on the web was refused"
  mkdir -p "$home/data/pick-shot"
  : > "$home/data/pick-shot/option-1-desktop.png"
  for name in option-1-phone option-2-desktop option-2-phone; do : > "$home/data/pick-shot/$name.png"; done
  if out=$(captain "$home" hold pick-shot --title "Pick a shot" --needs decision --reason "$named" \
    --option "Option 1" --option "Option 2" --recommend "Option 1" \
    --document "image:Option 1=$home/data/pick-shot/option-1-desktop.png" 2>&1); then
    fail "a question with one of its four pictures attached was accepted"
  fi
  assert_contains "$out" "file name: option-1-phone.png, option-2-desktop.png, option-2-phone.png." "the refusal does not name the pictures left out"
  assert_contains "$out" "reword the question without the file name" "the refusal does not say what to do when only the name is meant"
  captain "$home" hold pick-shot --title "Pick a shot" --needs decision --reason "$named" \
    --option "Option 1" --option "Option 2" --recommend "Option 1" \
    --document "image:Option 1=$home/data/pick-shot/option-1-desktop.png" \
    --document "image:option-1-phone=$home/data/pick-shot/option-1-phone.png" \
    --document "image:option-2-desktop=$home/data/pick-shot/option-2-desktop.png" \
    --document "image:Option-2-Phone.png=$home/data/pick-shot/option-2-desktop.png" >/dev/null \
    || fail "a question with every picture attached, by file name or by label, was refused"
  captain "$home" hold pick-shot --reason "Is option-1-desktop.png the one?" >/dev/null \
    || fail "a repeated question that keeps its picture was refused"
  if out=$(captain "$home" hold pick-shot --reason "Is option-1-desktop.png or option-3.png the one?" 2>&1); then
    fail "a reworded question that names a new picture was accepted"
  fi
  assert_contains "$out" "file name: option-3.png." "the refusal does not name only the new picture"
  assert_contains "$out" "--document 'image:Option 1=" "the suggested command drops the pictures the question keeps"
  pass "a picture a question names but does not attach, and a missing document, are refused"
}

# Two pictures with one file name are two pictures, and the command a refusal
# prints must be accepted once the files are where it says.
test_same_named_pictures_get_distinct_names() {
  local home out names
  home=$(page_home document-same-name)
  if out=$(captain "$home" hold pick-page --title "Pick a page" --needs decision \
    --reason "Is after/home.png better than before/home.png?" 2>&1); then fail "same-named pictures were accepted"; fi
  names=$(printf '%s\n' "$out" | grep -oE "$home/data/pick-page/[A-Za-z0-9._-]+[.]png" | sort -u)
  assert_equals 2 "$(printf '%s\n' "$names" | wc -l | tr -d ' ')" "the two pictures were given one name"
  mkdir -p "$home/data/pick-page"
  while IFS= read -r out; do : > "$out"; done <<<"$names"
  out=$(captain "$home" hold pick-page --title "Pick a page" --needs decision \
    --option After --option Before --recommend After \
    --reason "Is after/home.png better than before/home.png?" 2>&1) && fail "same-named pictures were accepted unattached"
  out=$(printf '%s\n' "$out" | sed -n 's/.*then run: bin\/fm-captain-hold.sh //p')
  eval "captain \"\$home\" $out" >/dev/null || fail "the suggested command was refused"
  pass "same-named pictures are told apart in the suggested command"
}

test_news_must_say_it_asks_nothing() {
  local home out
  home=$(page_home news-declares)
  : > "$home/config/fleet-ledger"
  if out=$(printf 'Which one?\n' | quarterdeck "$home" news crash "Pick one" 2>&1); then fail "news was accepted"; fi
  assert_contains "$out" "bin/fm-quarterdeck.sh fyi" "the refusal does not name fyi"
  assert_contains "$out" "bin/fm-captain-hold.sh hold" "the refusal does not name hold"
  [ -z "$(page_item "$home" fm-news:testhome:crash)" ] || fail "refused news was posted"
  if out=$(printf 'Which one?\n' | quarterdeck "$home" news --asks-nothing crash "Pick one" 2>&1); then fail "news --asks-nothing was accepted"; fi
  assert_contains "$out" "bin/fm-quarterdeck.sh fyi" "the refusal for --asks-nothing does not name fyi"
  assert_contains "$out" "bin/fm-captain-hold.sh hold" "the refusal for --asks-nothing does not name hold"
  [ -z "$(page_item "$home" fm-news:testhome:crash)" ] || fail "refused news --asks-nothing was posted"
  printf 'All clear.\n' | quarterdeck "$home" fyi all-clear "All clear" || fail "fyi failed"
  assert_equals "All clear" "$(jq -r '.title' <<<"$(page_item "$home" fm-news:testhome:all-clear)")" "fyi did not post"
  assert_equals "testhome" "$(grep -F '"event":"fyi.posted"' "$home/state/fleet-ledger.jsonl" | jq -r '.author')" "fyi.posted did not record home id as author"
  pass "retired news is refused with or without --asks-nothing while fyi posts and logs its author"
}

# A home with a large backlog holds more records than one command-line
# argument can carry; the records must reach the item builder through a file,
# not as a single argument, or every item fails to build and the home
# publishes nothing.
test_large_backlog_still_publishes() {
  local home item body i
  home=$(page_home big-backlog)
  captain "$home" hold decision-call --title "Decide the big thing" --reason "captain must decide" \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  body=$(head -c 4000 /dev/zero | tr '\0' 'x')
  for i in $(seq 1 30); do
    (cd "$home" && tasks-axi add "filler-$i" "filler $i" --kind ship --body "$body") >/dev/null \
      || fail "could not add filler task $i"
  done
  (cd "$home" && tasks-axi add blocked-filler "Blocked by the call" --kind ship --blocked-by decision-call) >/dev/null \
    || fail "could not add the blocked task"
  quarterdeck "$home" sync || fail "sync failed on a backlog larger than one command-line argument"
  item=$(page_item "$home" "fm:testhome:decision-call:1:$STAMP")
  [ -n "$item" ] || fail "no item was published for a large backlog: $(cat "$home/page.json" 2>/dev/null)"
  body=$(jq -r '.body' <<<"$item")
  assert_contains "$body" "captain must decide" "the body lost the question"
  assert_contains "$body" "- blocked-filler (Blocked by the call)" "the context does not name the task this call blocks"
  pass "a backlog larger than one command-line argument still publishes"
}

test_sparse_call_says_no_more_context() {
  local home body
  home=$(page_home sparse)
  captain "$home" hold bare-call --title "Bare call" --reason "captain must decide" --repo sample \
    --needs action >/dev/null \
    || fail "hold failed"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:bare-call:1:$STAMP)")
  assert_contains "$body" "No more context recorded." "a sparse call invented context instead of saying so: $body"
  pass "a call with little recorded context says so"
}

test_action_kind_and_capabilities() {
  local home item
  home=$(page_home action-kind)
  captain "$home" hold plug-in --title "Plug in the drive" --reason "captain must plug in the drive" \
    --repo sample --needs action >/dev/null || fail "hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:$STAMP)
  [ "$(jq -r '.kind' <<<"$item")" = question ] \
    || fail "an action item was sent although the page command does not offer the kind: $item"
  FAKE_QUARTERDECK_CAPS="action actions" captain "$home" hold plug-in --reason "captain must plug in the drive" \
    >/dev/null || fail "repeat hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:$STAMP)
  [ "$(jq -r '.kind' <<<"$item")" = action ] || fail "the action kind was not used once offered: $item"
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck"]' ] \
    || fail "a page command without the new answers was not sent the three it offers: $item"
  # That page refuses now, next, and drop outright, so a publish or sync that
  # sent them would fail; both must still succeed and keep the item current.
  jq -c --arg k "fm:testhome:plug-in:1:$STAMP" 'map(select(.key != $k))' "$home/page.json" \
    > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  FAKE_QUARTERDECK_CAPS="action actions" captain "$home" hold plug-in --reason "captain must plug in the drive" \
    >/dev/null || fail "a publish to a page without the new answers failed"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:plug-in:1:$STAMP)")" "plug in the drive" \
    "a page without the new answers never received the refreshed call"
  rm -rf "$home/state/quarterdeck/items"
  FAKE_QUARTERDECK_CAPS="action actions" quarterdeck "$home" sync \
    || fail "a sync to a page without the new answers failed"
  assert_not_contains "$(cat "$home/page.log")" "--action now" "a page without the new answers was sent one"
  FAKE_QUARTERDECK_CAPS="action actions priority-actions" captain "$home" hold plug-in \
    --reason "captain must plug in the drive" >/dev/null || fail "third hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:$STAMP)
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck","now","next","drop"]' ] \
    || fail "the new standard answers were not offered: $item"
  FAKE_QUARTERDECK_CAPS="action actions priority-actions already-done" captain "$home" hold plug-in \
    --reason "captain must plug in the drive" >/dev/null || fail "fourth hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:$STAMP)
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck","now","next","drop","already_done"]' ] \
    || fail "Already done was not offered: $item"
  pass "an action call publishes as an action item only when the page command offers it"
}

test_answer_settles_and_new_question_guard() {
  local home decision out item
  home=$(page_home settle)
  captain "$home" hold one-call --title "One call" --reason "captain must choose" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  decision="$home/decision.txt"
  printf 'Captain chose the first path.\n' > "$decision"
  captain "$home" answer one-call --decision-file "$decision" --source "captain chat" --release >/dev/null || fail "answer failed"
  item=$(page_item "$home" fm:testhome:one-call:1:$STAMP)
  [ "$(jq -r '.status' <<<"$item")" = closed ] || fail "the answer did not resolve the item: $item"
  [ ! -e "$home/state/quarterdeck/items/one-call.1.$STAMP.rec" ] || fail "the settled record was kept"
  if out=$(captain "$home" hold one-call --reason "captain must choose again" --needs decision --option yes --option no --recommend yes 2>&1); then
    fail "a re-hold of an answered call was accepted without --new-question: $out"
  fi
  assert_contains "$out" "Captain chose the first path." "the refusal did not show the recorded answer: $out"
  captain "$home" hold one-call --reason "captain must choose the next step" --needs decision --option yes --option no --recommend yes --new-question >/dev/null \
    || fail "--new-question did not allow a genuinely new question"
  [ -n "$(page_item "$home" fm:testhome:one-call:2:$STAMP)" ] || fail "the new question did not get a new key"
  pass "an answer settles the item, and re-asking an answered call needs --new-question"
}

test_shape_is_kept_on_repeat_and_dropped_on_new_lifecycle() {
  local home rec
  home=$(page_home shape)
  captain "$home" hold shaped --title "Shaped" --reason "captain must pick" --repo sample \
    --needs action --option a --option b >/dev/null || fail "hold failed"
  captain "$home" hold shaped --reason "captain must pick soon" >/dev/null || fail "repeat hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":"action","hold_options":["a","b"]}' ] || fail "a repeat hold dropped the shape: $rec"
  (cd "$home" && tasks-axi unhold shaped) >/dev/null || fail "could not unhold"
  captain "$home" hold shaped --new-question --reason "captain must pick again" --needs action >/dev/null || fail "new hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":"action","hold_options":[]}' ] || fail "a new hold lifecycle kept the old shape: $rec"
  (cd "$home" && tasks-axi unhold shaped) >/dev/null || fail "could not unhold"
  rm -f "$home/config/quarterdeck"
  captain "$home" hold shaped --reason "captain must pick without flag" >/dev/null || fail "flag-absent new hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":null,"hold_options":[]}' ] || fail "a flag-absent new hold lifecycle kept the old shape: $rec"
  pass "a repeat hold keeps what it needs and a new lifecycle starts without it"
}

test_sync_resolves_closed_calls_and_snoozes_dated_ones() {
  local home item
  home=$(page_home sync)
  captain "$home" hold gone-call --title "Gone" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi "done" gone-call) >/dev/null || fail "could not close the task directly"
  quarterdeck "$home" sync || fail "sync failed"
  quarterdeck "$home" sync || fail "repeat sync failed"
  [ "$(item_status "$home" fm:testhome:gone-call:1:$STAMP)" = open ] \
    || fail "sync closed a card that no recorded resolution covers"
  assert_equals 1 "$(grep -c 'card-unrecorded gone-call' "$home/state/.wake-queue")" \
    "sync did not report the uncovered card exactly once"
  printf 'Keep it.\n' > "$home/gone-answer.txt"
  captain "$home" answer gone-call --decision-file "$home/gone-answer.txt" --source "captain chat" >/dev/null \
    || fail "could not record the answer on the closed call"
  [ "$(item_status "$home" fm:testhome:gone-call:1:$STAMP)" = closed ] \
    || fail "a recorded answer did not close the card"
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated-call --title "Dated" --reason "captain revisits" \
    --repo sample --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "dated hold failed"
  item=$(page_item "$home" fm:testhome:dated-call:1:$STAMP)
  [ "$(jq -r '.snoozedUntil' <<<"$item")" = 2099-01-01 ] || fail "a dated hold was not published snoozed: $item"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS=snooze quarterdeck "$home" sync || fail "second sync failed"
  if grep -q '^add fm:' "$home/page.log"; then
    fail "an unchanged call was published again: $(cat "$home/page.log")"
  fi
  pass "sync keeps and reports a card closed without a resolution, snoozes dated holds, and skips unchanged items"
}

test_park_records_and_replays() {
  local home decision show out
  home=$(page_home park)
  captain "$home" hold maybe-idea --title "Maybe idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  decision="$home/park.txt"
  printf 'Not sure I ever want this.\n' > "$decision"
  out=$(captain "$home" park maybe-idea --decision-file "$decision" --source "captain chat") || fail "park failed: $out"
  assert_contains "$out" "parked: maybe-idea" "park did not report the park"
  show=$(tasks_in "$home" show maybe-idea --full)
  assert_contains "$show" "hold_kind: parked" "the task was not parked: $show"
  assert_contains "$show" "Resolution mode: parked" "park recorded no resolution: $show"
  assert_contains "$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -r '.backlog.records[] | select(.id == "maybe-idea") | .hold_reason')" \
    "not sure I ever want this" "the parked reason is missing"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:maybe-idea:1:$STAMP)")" = closed ] \
    || fail "park did not retire the page item"
  out=$(captain "$home" park maybe-idea --decision-file "$decision" --source "captain chat") || fail "an exact park replay failed: $out"
  assert_contains "$out" "parked: maybe-idea" "a park replay did not report the park"
  pass "park records the answer, parks the task, retires the item, and replays cleanly"
}

# The runner with this home's own claim root, bounded so a regression cannot hang the suite.
run_listener_once() {  # <home> <source-id>
  local home=$1 sid=$2
  page_env "$home" fm_run_timed 60 env \
    PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" start "$sid" 2>&1
}

# A source that runs the real poll once, then fails empty so the runner lets go.
write_once_source() {  # <home>
  local home=$1
  cat > "$home/once-source.sh" <<SH
#!/usr/bin/env bash
if [ ! -e "$home/once.done" ]; then
  : > "$home/once.done"
  FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 exec "$ROOT/bin/fm-procevent-quarterdeck.sh" poll \\
    --home "$home" --state "$home/state" --config "$home/config"
fi
exit 3
SH
  chmod +x "$home/once-source.sh"
}

arm_listener() {  # <home>
  local home=$1 sid=quarterdeck-testhome
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  captain "$home" bind "$sid" >/dev/null || fail "could not bind the listener"
  write_once_source "$home"
  run_procevent "$home" register quarterdeck "$sid" -- "$home/once-source.sh" >/dev/null \
    || fail "could not register the listener"
}

test_listener_applies_page_answers() {
  local home out show queue
  home=$(page_home listener)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  captain "$home" hold work-a --reason "captain must say whether to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  captain "$home" hold idea-b --title "Maybe idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  captain "$home" hold check-c --title "Check" --reason "captain must confirm" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer fm:testhome:pick-route:1:$STAMP north
  FAKE_QUARTERDECK_ACTION=backlog page_cli "$home" answer fm:testhome:work-a:1:$STAMP "queue it"
  FAKE_QUARTERDECK_ACTION=someday page_cli "$home" answer fm:testhome:idea-b:1:$STAMP "never mind"
  FAKE_QUARTERDECK_ACTION=recheck page_cli "$home" answer fm:testhome:check-c:1:$STAMP "is this still open?"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "the page answers never reached the intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show pick-route --full)
  assert_contains "$show" "state: done" "the plain answer did not close the decision"
  assert_contains "$show" "Answer: north" "the plain answer lost the captain's choice"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the Backlog answer did not release the work item: $show"
  assert_contains "$show" "Backlog: queue it" "the Backlog answer text is missing"
  show=$(tasks_in "$home" show idea-b --full)
  assert_contains "$show" "hold_kind: parked" "the someday answer did not park the call: $show"
  [ -n "$(ls "$home/state/reconcile-requests" 2>/dev/null)" ] || fail "the re-check answer filed no request"
  for key in pick-route work-a idea-b; do
    [ "$(jq -r '.status' <<<"$(page_item "$home" "fm:testhome:$key:1:$STAMP")")" = closed ] \
      || fail "the applied answer for $key left its item open"
  done
  for key in pick-route work-a idea-b check-c; do
    [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" "fm:testhome:$key:1:$STAMP")")" = true ] \
      || fail "the answer for $key was never marked received"
  done
  assert_result "$home" pick-route "closed; your answer is recorded"
  assert_result "$home" work-a "released to the backlog; it goes ahead when there is room"
  assert_result "$home" idea-b "parked; it stays in the backlog and is not asked again"
  assert_result "$home" check-c "re-checking whether this is still open"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: procevent quarterdeck quarterdeck-testhome 1" "the page answers produced no wake: $queue"
  pass "the listener applies plain, Backlog, someday, and re-check answers from the page"
}

# Redelivers an already-applied capture to the listener's autohandle, as the
# runner would after an interruption, under the original source and sequence.
replay_capture() {  # <home> <capture-json>
  local home=$1
  printf '%s\n' "$2" > "$home/replay.json"
  page_env "$home" env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" autohandle quarterdeck-testhome 1 "$home/replay.json"
}

test_listener_applies_now_next_and_drop() {
  local home out show capture task
  home=$(page_home now-next-drop)
  (cd "$home" && tasks-axi add plain-q "Already queued" --kind ship --repo sample) >/dev/null \
    || fail "could not add plain-q"
  for task in work-n work-x work-d; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer fm:testhome:work-n:1:$STAMP "Do it now"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-x:1:$STAMP "after the release"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer fm:testhome:work-d:1:$STAMP "superseded by the new design"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "the page answers never reached the intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show work-n --full)
  assert_contains "$show" "Resolution mode: released" "Do it now did not release the work item: $show"
  assert_contains "$show" "Do it now: start it next" "Do it now did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "a typed answer equal to the action label was recorded twice: $show"
  assert_contains "$show" "priority: 0" "Do it now did not put the task first in the queue: $show"
  assert_contains "$show" "held: no" "Do it now left the task held: $show"
  show=$(tasks_in "$home" show work-x --full)
  assert_contains "$show" "Resolution mode: released" "Next did not release the work item: $show"
  assert_contains "$show" "Next: queue it at the top" "Next did not record its answer: $show"
  assert_contains "$show" "Captain note: after the release" "Next lost the captain's words: $show"
  assert_contains "$show" "priority: 1" "Next did not put the task at the top of the queue: $show"
  show=$(tasks_in "$home" show work-d --full)
  assert_contains "$show" "state: done" "Drop did not close the task: $show"
  assert_contains "$show" "Drop: close it; this will not be done" "Drop did not record its answer: $show"
  assert_contains "$show" "Captain note: superseded by the new design" "Drop lost the captain's words: $show"
  assert_contains "$show" 'priority: "-"' "Drop set a queue priority: $show"
  for task in work-n work-x work-d; do
    [ "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" = closed ] || fail "the applied answer for $task left its item open"
  done
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" ready \
    | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); printf "%s ", $0; next } { r = 0 }')
  [ "$out" = "work-n work-x plain-q " ] \
    || fail "firstmate's ready list does not put Do it now, then Next, ahead of queued work: $out"
  assert_result "$home" work-n "released to start now; it is first in the queue"
  assert_result "$home" work-x "released to go next; it is at the top of the queue"
  assert_result "$home" work-d "dropped; closed as will not do, with your words recorded"
  capture=$(printf '%s\t%s\t%s\n' work-n now "Do it now" work-x next "after the release" \
      work-d drop "superseded by the new design" \
    | jq -cRs --arg st "$STAMP" '{items: [split("\n")[] | select(length > 0) | split("\t")
        | {key:"fm:testhome:\(.[0]):1:\($st)", task:.[0], occurrence:1, trigger:"answer", mode:"release",
           answer:.[2], action:.[1], answeredAt:"", snoozedUntil:"", responseId:""}]}')
  # A stale result on each item proves the replay ran to a recorded close.
  for task in work-n work-x work-d; do
    quarterdeck "$home" result "fm:testhome:$task:1:$STAMP" "stale" || fail "could not stage a stale result for $task"
  done
  replay_capture "$home" "$capture" >/dev/null 2>&1 || true
  for task in work-n work-x work-d; do
    show=$(tasks_in "$home" show "$task" --full)
    [ "$(grep -o 'Resolution mode:' <<<"$show" | wc -l)" -eq 1 ] || fail "the replay recorded $task's answer twice: $show"
  done
  assert_contains "$(tasks_in "$home" show work-n --full)" "priority: 0" "the replay changed the Do it now priority"
  assert_contains "$(tasks_in "$home" show work-x --full)" "priority: 1" "the replay changed the Next priority"
  assert_contains "$(tasks_in "$home" show work-d --full)" "state: done" "the replay reopened the dropped task"
  assert_result "$home" work-n "released to start now; it is first in the queue"
  assert_result "$home" work-x "released to go next; it is at the top of the queue"
  assert_result "$home" work-d "dropped; closed as will not do, with your words recorded"
  pass "the listener applies Do it now, Next, and Drop, and an exact replay of each is a no-op"
}

test_page_button_text_is_never_a_captain_note() {
  local home out show task
  home=$(page_home page-button-text)
  for task in work-x work-y work-d; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  # The page sends its own button text as the answer when the captain types
  # nothing: the default texts and the page's current "Next up" label are the
  # page speaking, never words the captain typed.
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-x:1:$STAMP "Next up: do it after what is running"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-y:1:$STAMP "Next up"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer fm:testhome:work-d:1:$STAMP "Drop it: I do not want this done"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the page answers never reached the listener: $out"
  show=$(tasks_in "$home" show work-x --full)
  assert_contains "$show" "Resolution mode: released" "the default-text Next did not release the work item: $show"
  assert_contains "$show" "Next: queue it at the top" "the default-text Next did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "the page's default Next text became a captain note: $show"
  show=$(tasks_in "$home" show work-y --full)
  assert_contains "$show" "Resolution mode: released" "the Next up label did not release the work item: $show"
  assert_not_contains "$show" "Captain note:" "the page's Next up label became a captain note: $show"
  show=$(tasks_in "$home" show work-d --full)
  assert_contains "$show" "state: done" "the default-text Drop did not close the task: $show"
  assert_contains "$show" "Drop: close it; this will not be done" "the default-text Drop did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "the page's default Drop text became a captain note: $show"
  pass "the page's own button text is never recorded as a captain note"
}

test_a_priority_that_could_not_be_set_is_reported() {
  local home key show
  home=$(page_home now-priority-fail)
  key=fm:testhome:work-n:1:$STAMP
  (cd "$home" && tasks-axi add work-n "Build it" --kind ship --repo sample) >/dev/null || fail "could not add work-n"
  captain "$home" hold work-n --reason "captain must say when to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "$key" "Do it now"
  arm_listener "$home"
  fail_tasks_once "$home" "--priority"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected priority failure never fired"
  show=$(tasks_in "$home" show work-n --full)
  assert_contains "$show" "Resolution mode: released" "the recorded release was undone by the priority failure: $show"
  assert_contains "$show" 'priority: "-"' "the failed priority was reported set: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the released Do it now left its item open"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$key")")" \
    "released, but its queue priority could not be set" "the page does not say the priority is still owed"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "check: quarterdeck-priority work-n:" \
    "firstmate was not told with the quarterdeck-priority check wake"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "update work-n --priority 0" \
    "firstmate was not told which priority is still owed"
  assert_equals "work-n" "$(cat "$home/data/queue-order")" \
    "a failed priority write skipped the queue-order placement"
  pass "a Do it now whose priority could not be set after the release says so on the page and wakes firstmate"
}

test_a_refused_release_keeps_the_previous_priority() {
  local home key show before
  for before in 3 none; do
    home=$(page_home "now-refused-$before")
    key=fm:testhome:work-n:1:$STAMP
    (cd "$home" && tasks-axi add work-n "Build it" --kind ship --repo sample) >/dev/null || fail "could not add work-n"
    [ "$before" = none ] || (cd "$home" && tasks-axi update work-n --priority "$before") >/dev/null \
      || fail "could not set the starting priority"
    captain "$home" hold work-n --reason "captain must say when to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
    FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "$key" "Do it now"
    printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
    arm_listener "$home"
    run_listener_once "$home" quarterdeck-testhome >/dev/null
    show=$(tasks_in "$home" show work-n --full)
    assert_contains "$show" "hold_kind: captain" "a release was applied while away: $show"
    [ "$before" != none ] || before='"-"'
    assert_contains "$show" "priority: $before" "the refused Do it now changed the queue priority: $show"
    # Still away, the captain changes the answer to Backlog; back, it applies
    # with the priority the task had before Do it now was ever pressed.
    FAKE_QUARTERDECK_NOW=2026-01-02T09:00:00Z FAKE_QUARTERDECK_ACTION=backlog page_cli "$home" answer "$key" "queue it"
    rm -f "$home/state/.afk" "$home/once.done"
    run_listener_once "$home" quarterdeck-testhome >/dev/null
    show=$(tasks_in "$home" show work-n --full)
    assert_contains "$show" "Backlog: queue it" "the changed Backlog answer was not applied: $show"
    assert_contains "$show" "priority: $before" "the refused Do it now left a priority behind on the Backlog release: $show"
    assert_result_key "$home" "$key" "released to the backlog; it goes ahead when there is room"
  done
  pass "a refused Do it now never touches the priority, and a later Backlog answer releases the task without it"
}

# Answers Drop on drop-me, held for the captain, and asserts it is refused with
# the given reason, left held, and not retried.
# The answer texts are the ones Quarterdeck's formatAlreadyDoneText writes: its
# default sentence, or its label in front of what the captain typed. Every task
# is a held work item, whose recorded close mode would release it to start.
test_listener_closes_already_done_as_done() {
  local home show capture task before
  home=$(page_home already-done)
  for task in work-a work-b work-c; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-a:1:$STAMP "Already done: this work is already finished"
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-b:1:$STAMP "Already done: merged last night"
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-c:1:$STAMP "already done in the spring release"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  for task in work-a work-b work-c; do
    show=$(tasks_in "$home" show "$task" --full)
    assert_contains "$show" "state: done" "Already done did not close $task: $show"
    assert_contains "$show" "Already done: close it as finished" "Already done did not record its answer: $show"
    assert_not_contains "$show" "Resolution mode: released" "Already done released $task to start: $show"
    assert_not_contains "$show" "will not be done" "Already done was recorded as a drop: $show"
    [ "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" = closed ] || fail "the applied answer for $task left its item open"
    assert_result "$home" "$task" "closed as already done; your answer is recorded"
  done
  assert_not_contains "$(tasks_in "$home" show work-a --full)" "Captain note:" "the page's default text became a captain note"
  assert_contains "$(tasks_in "$home" show work-b --full)" "Captain note: merged last night" "the captain's note was lost"
  assert_contains "$(tasks_in "$home" show work-c --full)" "Captain note: already done in the spring release" "the captain's own wording was lost"
  capture=$(find "$home/state" -type f -name '*.result' -exec grep -l 'merged last night' {} + | head -n 1)
  [ -n "$capture" ] || fail "no capture was kept to replay"
  before=$(tasks_in "$home" show work-b --full)
  replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "$before" "$(tasks_in "$home" show work-b --full)" "a replay applied Already done again"
  assert_result "$home" work-b "closed as already done; your answer is recorded"
  pass "Already done closes a held work item as done, with the captain's note, and never releases or drops it"
}

# An answer action newer than this home, and an answer that carries no text.
test_an_answer_this_home_does_not_know_stays_held_and_says_so() {
  local home main show notes
  home=$(page_home unknown-answer)
  main=$(close_home "$home")
  captain "$home" hold pick-a --title "Pick a" --reason "captain must decide a" --repo sample --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=teleport page_cli "$home" answer fm:testhome:pick-a:1:$STAMP "Move it to the other yard"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show pick-a --full)
  assert_contains "$show" "hold_kind: captain" "an unknown answer released the hold: $show"
  assert_not_contains "$show" "Resolution mode:" "an unknown answer was recorded as applied: $show"
  assert_result "$home" pick-a 'not applied: this home does not know the answer "teleport"; it stays held'
  [ "$(item_status "$home" "fm:testhome:pick-a:1:$STAMP")" = answered ] || fail "an unknown answer retired its item"
  notes=$(inbox_notes "$main")
  assert_contains "$notes" "Move it to the other yard" "the main home never heard of an answer nobody applied: $notes"
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$notes" "$(inbox_notes "$main")" "an unknown answer was handed over again on a retry"
  replay_capture "$home" "$(jq -cn --arg st "$STAMP" '{items: [{key:"fm:testhome:pick-a:1:\($st)", task:"pick-a",
    occurrence:1, trigger:"answer", mode:"done", answer:"", action:"", answeredAt:"", snoozedUntil:"", responseId:""}]}')" \
    >/dev/null 2>&1 || true
  assert_result "$home" pick-a "not applied: the answer has no text; it stays held"
  assert_contains "$(tasks_in "$home" show pick-a --full)" "hold_kind: captain" "an empty answer released the hold"
  pass "an answer this home does not know, or one with no text, stays held and says it was not applied"
}

# Already done on a notice closes it. An open home is told, with nothing to do;
# a home closed on purpose needs nobody.
test_already_done_on_a_notice_asks_for_nothing() {
  local home main="" where caps="wait response result-text" key=fm-news:testhome:crash notes
  for where in open closed; do
    home=$(page_home "notice-done-$where")
    [ "$where" = open ] || main=$(close_home "$home")
    printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Already done: restarted it" --action already_done
    rm -f -- "$home/state/.wake-queue"
    arm_listener "$home"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    jq -e '.status == "closed" and .result == "closed as already done" and .ackedResponse == .responseId' \
      <<<"$(page_item "$home" "$key")" >/dev/null || fail "the notice was not settled: $(page_item "$home" "$key")"
    notes=$(inbox_notes "$home")
    if [ "$where" = open ]; then
      assert_contains "$notes" "restarted it" "the captain's words on the notice were lost: $notes"
      assert_not_contains "$notes" "act on it" "Already done was handed over as work: $notes"
    else
      assert_not_contains "$notes" "restarted it" "a closed home was handed a settled notice: $notes"
      assert_not_contains "$(inbox_notes "$main")" "restarted it" "the main home was told of a settled notice"
      [ ! -s "$home/state/.wake-queue" ] || fail "a settled notice woke the closed home: $(cat "$home/state/.wake-queue")"
    fi
  done
  pass "Already done on a notice settles it and asks nobody for work"
}

check_drop_refused() {  # <home> <reason>
  local home=$1 key=fm:testhome:drop-me:1:$STAMP show
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer "$key" "not needed"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show drop-me --full)
  assert_contains "$show" "hold_kind: captain" "a refused Drop released the hold: $show"
  assert_not_contains "$show" "state: done" "a refused Drop closed the task: $show"
  assert_not_contains "$show" "Resolution mode:" "a refused Drop recorded an answer: $show"
  assert_result_key "$home" "$key" "not applied: $2; it stays held"
  [ "$(item_status "$home" "$key")" = answered ] || fail "a refused Drop retired its item"
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_not_contains "$(tasks_in "$home" show drop-me --full)" "state: done" "a refused Drop was applied on a retry"
}

test_drop_is_refused_for_dependents_and_live_work() {
  local home key
  home=$(page_home drop-dependents)
  (cd "$home" && tasks-axi add drop-me "Build base" --kind ship --repo sample \
    && tasks-axi add needs-it "Build on top" --kind ship --repo sample --blocked-by drop-me) >/dev/null \
    || fail "could not add the tasks"
  check_drop_refused "$home" "Another task depends on this (needs-it); park it instead"
  assert_contains "$(tasks_in "$home" show needs-it --full)" "blocked: yes" "a refused Drop unblocked the dependent"

  home=$(page_home drop-in-flight)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample && tasks-axi start drop-me) >/dev/null \
    || fail "could not start drop-me"
  printf 'kind=ship\nproject=sample\n' > "$home/state/drop-me.meta"
  check_drop_refused "$home" "This work is in flight; stop it first, or park it instead"

  # Marked in flight, but no worker was ever recorded: nothing to stop.
  home=$(page_home drop-no-worker)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample && tasks-axi start drop-me) >/dev/null \
    || fail "could not start drop-me"
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  key=fm:testhome:drop-me:1:$STAMP
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer "$key" "not needed"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show drop-me --full)" "state: done" "Drop did not close an item with no worker record"

  home=$(page_home drop-pr)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample \
    --pr https://github.com/o/r/pull/7) >/dev/null || fail "could not add drop-me"
  check_drop_refused "$home" "This has a pull request (https://github.com/o/r/pull/7); close it first, or park it instead"
  pass "Drop is refused, left held, and not retried while a task depends on it, it is in flight, or it has a PR"
}

test_a_refused_drop_writes_its_result_through_the_page_command() {
  local home key show item
  home=$(page_home drop-result)
  (cd "$home" && tasks-axi add drop-me "Build base" --kind ship --repo sample \
    && tasks-axi add needs-it "Build on top" --kind ship --repo sample --blocked-by drop-me) >/dev/null \
    || fail "could not add the tasks"
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  key=fm:testhome:drop-me:1:$STAMP
  FAKE_QUARTERDECK_ACTION=drop FAKE_QUARTERDECK_CAPS="response result-text" \
    page_cli "$home" answer "$key" "Drop it: I do not want this done"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="response result-text" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show drop-me --full)
  assert_contains "$show" "hold_kind: captain" "a refused Drop released the hold: $show"
  assert_not_contains "$show" "state: done" "a refused Drop closed the task: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.result' <<<"$item")" \
    = "not applied: Another task depends on this (needs-it); park it instead; it stays held" ] \
    || fail "the refused Drop's result line never reached the page: $item"
  pass "a refused Drop writes its not-applied result line through the page command"
}

test_listener_keeps_a_release_refused_while_away() {
  local caps
  for caps in '' wait; do
    FAKE_QUARTERDECK_CAPS=$caps check_refused_release_is_retried "away-${caps:-list}"
  done
  pass "a release stays refused while away, the page shows why, and a later retry applies it with or without wait"
}

check_refused_release_is_retried() {  # <name>
  local home out show body
  home=$(page_home "$1")
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold work-a --reason "captain must say whether to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  page_cli "$home" answer fm:testhome:work-a:1:$STAMP "go ahead"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "hold_kind: captain" "a release was applied while away: $show $out"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:work-a:1:$STAMP)")
  assert_contains "$(tail -n 1 <<<"$body")" "Result: not applied:" "the refused answer shows no reason on the page: $body"
  assert_contains "$body" "it will be retried" "the refused answer does not say it will be retried: $body"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:work-a:1:$STAMP)")" = answered ] \
    || fail "the refused answer did not stay answered on the page"
  [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" fm:testhome:work-a:1:$STAMP)")" = true ] \
    || fail "the refused answer was never marked received"
  # Back from away, a due retry applies the same acknowledged answer.
  rm -f "$home/state/.afk" "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the retried answer was not applied: $show"
  assert_result "$home" work-a "released; the held work can go ahead"
}

test_listener_applies_a_later_snooze() {
  local home show
  home=$(page_home snooze)
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold later-call --title "Later" --reason "captain must decide later" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  page_cli "$home" snooze fm:testhome:later-call:1:$STAMP --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show later-call --full)
  assert_contains "$show" "hold_until: 2099-02-03" "the Later answer did not defer the hold: $show"
  assert_contains "$show" "hold_kind: captain" "the Later answer changed the hold kind: $show"
  assert_result "$home" later-call "re-held until 2099-02-03"
  pass "a Later snooze on the page defers the hold with the same reason"
}

test_cleanup_raises_sibling_notices() {
  local home queue
  home=$(page_home siblings)
  (cd "$home" && tasks-axi add origin-task "Origin work" --kind ship --repo sample) >/dev/null || fail "could not add the origin"
  captain "$home" hold side-call --title "Side call" --reason "captain must decide the side call" --repo sample \
    --origin origin-task --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  captain "$home" hold other-call --title "Other call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  quarterdeck "$home" siblings origin-task || fail "siblings failed"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: hold-sibling side-call" "no notice for the call this task originated: $queue"
  case "$queue" in *other-call*) fail "an unrelated call was flagged: $queue" ;; esac
  pass "cleanup asks for a re-check of each open call its task originated"
}

test_serve_adopts_an_active_service() {
  local home out
  home=$(page_home serve)
  cat > "$home/fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/systemctl.log"
case "\$*" in
  "--user is-active attention-axi-web.service") echo active; exit 0 ;;
  *) echo inactive; exit 3 ;;
esac
SH
  chmod +x "$home/fakebin/systemctl"
  # The default ledger, which here is under the temporary XDG_DATA_HOME.
  out=$(SHARED_LEDGER="$XDG_DATA_HOME/firstmate-quarterdeck" quarterdeck "$home" serve) || fail "serve failed: $out"
  assert_contains "$out" "page: http://127.0.0.1:4999/" "serve did not print the page link: $out"
  if grep -q ' start ' "$home/systemctl.log"; then
    fail "serve started a service although one was active"
  fi
  pass "serve adopts an active page service and prints the link"
}

item_status() {  # <home> <key>
  jq -r '.status // "absent"' <<<"$(page_item "$1" "$2")"
}

test_a_new_hold_lifecycle_gets_a_new_item() {
  local home first second item
  home=$(page_home lifecycle)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold again --title "Again" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  first=fm:testhome:again:1:$STAMP
  (cd "$home" && tasks-axi unhold again) >/dev/null || fail "could not unhold"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$first")" = open ] || fail "sync closed an unanswered card after a bare unhold"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold again --reason "captain must decide again" \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "second hold failed"
  second=fm:testhome:again:2:20260203040506
  [ "$(item_status "$home" "$second")" = open ] \
    || fail "a call held again is invisible on the page: $(cat "$home/page.json")"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "re-holding through fm-captain-hold.sh left the older kept card open: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "superseded older card did not record the acting supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: captain must decide again" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "replaced older card did not record what replaced it: $item"
  assert_contains "$(tasks_in "$home" show again --full)" "Reconciled by: firstmate" \
    "the replaced question has no recorded reconcile"
  [ ! -e "$home/state/quarterdeck/items/again.1.$STAMP.rec" ] \
    || fail "superseded older card left its local item record behind"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after the second hold failed"
  [ "$(item_status "$home" "$second")" = open ] || fail "sync closed the live replacement card"
  printf 'Yes.\n' > "$home/again-answer.txt"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer again --decision-file "$home/again-answer.txt" --source "captain chat" >/dev/null \
    || fail "answer failed"
  item=$(page_item "$home" "$second")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "a recorded answer left the replacement card open: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answer did not attribute close to captain: $item"
  pass "a call held again records a reconcile and closes its older kept card so only the new card is open"
}

test_sync_rebuilds_a_lost_page_and_registers_the_listener() {
  local home list
  home=$(page_home rebuild)
  captain "$home" hold lost --title "Lost" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  rm -f "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "fm:testhome:lost:1:$STAMP")" = open ] || fail "sync did not republish a lost item"
  list=$(run_procevent "$home" list)
  assert_contains "$list" "quarterdeck-testhome" "sync did not register the answer listener: $list"
  pass "sync republishes an item the page lost and registers the listener"
}

test_start_syncs_although_the_server_cannot_start() {
  local home
  home=$(page_home noserver 'home-id=testhome
port=1
web=no-such-page-server
unit=no-such-page.service')
  captain "$home" hold waiting --title "Waiting" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  rm -f "$home/page.json"
  cat > "$home/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 3
SH
  chmod +x "$home/fakebin/systemctl"
  printf '#!/usr/bin/env bash\nexit 127\n' > "$home/fakebin/firstmate-quarterdeck-web"
  cp "$home/fakebin/firstmate-quarterdeck-web" "$home/fakebin/attention-axi-web"
  chmod +x "$home/fakebin/firstmate-quarterdeck-web" "$home/fakebin/attention-axi-web"
  if FM_QUARTERDECK_RUNTIME_DIR="$home" quarterdeck "$home" start >/dev/null 2>&1; then
    fail "start reported success although the server cannot start"
  fi
  [ "$(item_status "$home" "fm:testhome:waiting:1:$STAMP")" = open ] || fail "a server failure stopped the sync"
  assert_contains "$(run_procevent "$home" list)" "quarterdeck-testhome" "a server failure lost the listener"
  pass "start still syncs and listens when the page server cannot start"
}

test_a_removed_date_clears_the_page_snooze() {
  local home key today
  home=$(page_home unsnooze)
  key=fm:testhome:dated:1:$STAMP
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --title "Dated" --reason "captain revisits" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain revisits" --until 2099-01-01 >/dev/null \
    || fail "dated repeat hold failed"
  : > "$home/page.log"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  if grep -q "^ack $key" "$home/page.log"; then
    fail "the home's own date was read back as a captain snooze: $(cat "$home/page.log")"
  fi
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain revisits" >/dev/null \
    || fail "undated repeat hold failed"
  today=$(date -u +%Y-%m-%d)
  [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = "$today" ] \
    || fail "the page stayed snoozed on a live call: $(page_item "$home" "$key")"
  pass "a date set by the home is not read back, and removing it unsnoozes the item"
}

test_later_keeps_the_hold_and_reports_a_refusal_once() {
  local home key body policy
  home=$(page_home later-keeps)
  key=fm:testhome:expired:1:$STAMP
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold expired --title "Expired" --reason "captain must decide (soon)" \
    --repo sample --option north --option south --recommend north --until 2000-01-01 >/dev/null || fail "hold failed"
  mkdir -p "$home/data/expired"
  policy="$home/data/expired/hold-pr-policy.json"
  printf '{}\n' > "$policy"
  page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show expired --full)" "hold_until: 2099-02-03" "Later did not move the date"
  [ -f "$policy" ] || fail "Later dropped the PR settlement policy"
  [ "$(jq -c '.options' <<<"$(page_item "$home" "$key")")" = '["north","south"]' ] || fail "Later dropped the options"
  [ "$(item_status "$home" "$key")" = open ] || fail "Later replaced the item"

  (cd "$home" && tasks-axi unhold expired) >/dev/null || fail "could not unhold"
  page_cli "$home" snooze "$key" --until 2099-03-04
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  body=$(jq -r '.body' <<<"$(page_item "$home" "$key")")
  assert_contains "$body" "Result: not applied: task expired is not held for the captain" \
    "the refused Later does not say why: $body"
  : > "$home/page.log"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  if grep -q '^add fm:' "$home/page.log"; then
    fail "a refused Later was retried at once: $(cat "$home/page.log")"
  fi
  pass "Later moves only the date, and a refused one says why and waits before retrying"
}

test_an_old_answer_never_reaches_a_newer_question() {
  local home show old new item
  home=$(page_home stale)
  old=fm:testhome:asked:1:$STAMP
  new=fm:testhome:asked:2:20260203040506
  captain "$home" hold asked --title "Asked" --reason "captain must decide the first thing" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer "$old" "yes to the first"
  (cd "$home" && tasks-axi unhold asked) >/dev/null || fail "could not unhold"
  mv "$home/config/quarterdeck" "$home/flag"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z captain "$home" hold asked --reason "captain must decide the second thing" \
    >/dev/null || fail "second hold failed"
  mv "$home/flag" "$home/config/quarterdeck"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show asked --full)
  assert_contains "$show" "hold_kind: captain" "an old answer resolved a newer question: $show"
  case "$show" in *"yes to the first"*) fail "an old answer was recorded on a newer question: $show" ;; esac
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$old")")" "Result: not applied: a newer question" \
    "the old item does not say its answer was dropped"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after stale answer failed"
  item=$(page_item "$home" "$old")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire the superseded old card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "sync did not attribute supersede to the acting supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: captain must decide the second thing" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "sync did not pass the recorded replacement cause: $item"
  assert_equals "open" "$(item_status "$home" "$new")" "sync did not leave the newer card open"
  pass "an answer to a replaced question is never applied to the newer one"
}

test_reconcile_note_replaces_the_recheck_result() {
  local home key body note
  home=$(page_home recheck-note)
  key=fm:testhome:check:1:$STAMP
  captain "$home" hold check --title "Check" --reason "captain must confirm" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=recheck page_cli "$home" answer "$key" "still open?"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  note="$home/note.txt"
  printf 'The question still stands.\n' > "$note"
  captain "$home" reconcile note check --note-file "$note" >/dev/null || fail "reconcile note failed"
  body=$(jq -r '.body' <<<"$(page_item "$home" "$key")")
  [ "$(tail -n 1 <<<"$body")" = "Result: still open (checked 2026-01-02): The question still stands." ] \
    || fail "the re-check outcome did not replace the pending line: $body"
  case "$body" in *"Task note: "*) fail "re-check bookkeeping shows as the task note: $body" ;; esac
  pass "a reconcile note replaces the pending re-check line"
}

test_auto_recheck_retries_a_request_that_was_not_filed() {
  local home
  home=$(page_home auto 'home-id=testhome
auto-recheck-days=7')
  FM_CAPTAIN_HOLD_NOW=2020-01-01T00:00:00Z captain "$home" hold old-call --title "Old" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  : > "$home/state/reconcile-requests"
  if quarterdeck "$home" sync >/dev/null 2>&1; then
    fail "sync reported success although the request was not filed"
  fi
  rm -f "$home/state/reconcile-requests"
  quarterdeck "$home" sync || fail "second sync failed"
  [ -f "$home/state/reconcile-requests/old-call.request" ] || fail "the failed re-check was not retried"
  [ "$(grep -c 'check: reconcile-request old-call' "$home/state/.wake-queue")" = 1 ] \
    || fail "the new re-check request did not raise one wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  sed -i.bak 's/^rechecked_at=.*/rechecked_at=0/' "$home"/state/quarterdeck/items/old-call.*.rec
  quarterdeck "$home" sync || fail "third sync failed"
  [ "$(grep -c 'check: reconcile-request old-call' "$home/state/.wake-queue")" = 1 ] \
    || fail "an already-filed re-check raised another wake: $(cat "$home/state/.wake-queue")"
  pass "an automatic re-check that was not filed is retried, and a new request wakes once"
}

# A tasks-axi that fails the first call whose arguments contain the text in
# <home>/fail-once, then removes that file; every other call is the real one.
fail_tasks_once() {  # <home> <argument text>
  local home=$1
  printf '%s\n' "$2" > "$home/fail-once"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
flag="$(dirname "$0")/../fail-once"
if [ -f "$flag" ] && [[ " $* " == *" $(cat "$flag") "* ]]; then
  rm -f -- "$flag"
  echo "error: injected failure" >&2
  exit 1
fi
exec "${REAL_TASKS_AXI:?}" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
}

test_an_interrupted_park_is_finished_not_asked_again() {
  local home key show
  home=$(page_home park-interrupted)
  key=fm:testhome:idea:1:$STAMP
  captain "$home" hold idea --title "Idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=someday page_cli "$home" answer "$key" "never mind"
  arm_listener "$home"
  fail_tasks_once "$home" "--kind parked"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected park failure never fired"
  show=$(tasks_in "$home" show idea --full)
  assert_contains "$show" "hold_kind: captain" "the park was not interrupted: $show"
  assert_contains "$show" "Resolution mode: parked" "the interrupted park left no resolution record: $show"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$key")" = answered ] || fail "sync retired the interrupted call's item"
  if jq -e '.[] | select(.key | startswith("fm:testhome:idea:2:"))' "$home/page.json" >/dev/null; then
    fail "sync asked the interrupted call again under a new key: $(cat "$home/page.json")"
  fi
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show idea --full)
  assert_contains "$show" "hold_kind: parked" "the retry did not finish the park: $show"
  [ "$(grep -o 'Resolution recorded by fm-captain-hold[.]' <<<"$show" | wc -l | tr -d ' ')" = 1 ] \
    || fail "the retry wrote a second resolution record: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the finished park left its item open"
  assert_result_key "$home" "$key" "parked; it stays in the backlog and is not asked again"
  pass "an interrupted park is finished by its retry, never asked again"
}

test_an_interrupted_answer_close_is_finished() {
  local home key show
  home=$(page_home answer-interrupted)
  key=fm:testhome:pick:1:$STAMP
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer "$key" north
  arm_listener "$home"
  fail_tasks_once "$home" "done pick"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected close failure never fired"
  show=$(tasks_in "$home" show pick --full)
  assert_contains "$show" "state: done" "the listener did not finish the interrupted close: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the finished answer left its item open"
  assert_result_key "$home" "$key" "closed; your answer is recorded"
  pass "an answer whose close was interrupted is finished by the listener's replay"
}

test_a_failed_later_keeps_the_captains_date() {
  local caps
  for caps in snooze 'snooze wait'; do
    check_failed_later_is_retried "later-failed-${caps// /-}" "$caps"
  done
  pass "a Later that failed keeps the captain's date on the page until its retry applies it, with or without wait"
}

check_failed_later_is_retried() {  # <name> <caps>
  local home key caps=$2
  home=$(page_home "$1")
  key=fm:testhome:dated:1:$STAMP
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold dated --title "Dated" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "hold failed"
  page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  fail_tasks_once "$home" "2099-02-03"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected re-hold failure never fired"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$key")")" "Result: not applied:" \
    "the failed Later does not say so"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync || fail "sync failed"
  [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = 2099-02-03 ] \
    || fail "sync overwrote the captain's pending date: $(page_item "$home" "$key")"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show dated --full)" "hold_until: 2099-02-03" "the retried Later was not applied"
}

test_a_failed_later_never_outlives_a_new_date() {
  local home key next today real_date
  # One fixed day for the script and the check, so midnight cannot fall between them.
  today=2098-05-06
  real_date=$(command -v date)
  for next in redated later; do
    home=$(page_home "later-overtaken-$next")
    cat > "$home/fakebin/date" <<SH
#!/usr/bin/env bash
[ "\$*" != "-u +%Y-%m-%d" ] || { echo $today; exit 0; }
exec "$real_date" "\$@"
SH
    chmod +x "$home/fakebin/date"
    key=fm:testhome:dated:1:$STAMP
    FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --title "Dated" --reason "captain must decide" --repo sample \
      --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "hold failed"
    page_cli "$home" snooze "$key" --until 2099-02-03
    arm_listener "$home"
    fail_tasks_once "$home" "2099-02-03"
    FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
    [ ! -e "$home/fail-once" ] || fail "the injected re-hold failure never fired"
    [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" "$key")")" = true ] \
      || fail "a refused Later was never marked received"
    if [ "$next" = redated ]; then
      FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain must decide" --until 2099-03-04 >/dev/null \
        || fail "re-dating hold failed"
    else
      page_cli "$home" snooze "$key" --until 2099-03-04
      rm -f "$home/once.done"
      FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
    fi
    FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain must decide" >/dev/null \
      || fail "undated hold failed"
    [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = "$today" ] \
      || fail "an overtaken Later ($next) kept a live call snoozed: $(page_item "$home" "$key")"
  done
  pass "a re-date or a newer Later ends a failed Later, and a refused one is acknowledged"
}

test_response_ids_reach_ack_and_result_when_offered() {
  local home key item body
  home=$(page_home response-ids)
  key=fm:testhome:pick:1:$STAMP
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=response page_cli "$home" answer "$key" north
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=response run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$key")
  [ -n "$(jq -r '.responseId // empty' <<<"$item")" ] || fail "the fake page sent no response id: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "received was not acknowledged with the response id: $item"
  [ "$(jq -r '.resultResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "the result did not carry the response id: $item"
  [ "$(jq -r '.result' <<<"$item")" = "closed; your answer is recorded" ] || fail "the result went astray: $item"
  body=$(jq -r '.body' <<<"$item")
  case "$body" in *"Result: "*) fail "a page with a result command still got a body result line: $body" ;; esac
  pass "response ids reach ack and result when the page command offers them"
}

test_result_passes_the_line_as_text_when_the_page_command_requires_it() {
  local home key item
  home=$(page_home result-text)
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  key=fm:testhome:pick:1:$STAMP
  FAKE_QUARTERDECK_CAPS="response result-text" quarterdeck "$home" result "$key" "closed; your answer is recorded" \
    || fail "the result command failed against a page command that requires --text"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.result' <<<"$item")" = "closed; your answer is recorded" ] \
    || fail "the result line did not reach the page command: $item"
  case "$(cat "$home/page.log")" in
    *'--text '*) ;;
    *) fail "the result line was not passed as --text: $(cat "$home/page.log")" ;;
  esac
  pass "the result command passes its line as --text to a page command that requires it"
}

test_removing_the_flag_retires_the_listener() {
  local home out
  home=$(page_home turned-off)
  quarterdeck "$home" listen >/dev/null || fail "listen failed"
  rm -f "$home/config/quarterdeck"
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "retired: quarterdeck-testhome" "the listener stayed registered: $out"
  [ ! -s "$home/state/.wake-queue" ] || fail "turning the page off raised a wake: $(cat "$home/state/.wake-queue")"
  pass "removing the flag retires the listener quietly"
}

test_wait_events_shape_handles_answer_snooze_and_recheck() {
  local home caps out show item
  caps="action actions snooze wait response"
  home=$(page_home wait-events)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick" \
    --repo sample --option A --option B --recommend A >/dev/null || fail "hold pick-route failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold work-a --reason "captain must say whether to build it" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold work-a failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold later-call --title "Later" --reason "captain must decide later" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold later-call failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold check-c --title "Check" --reason "captain must confirm" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold check-c failed"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:pick-route:1:$STAMP" "A"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:work-a:1:$STAMP" "queue it" --action backlog
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" snooze "fm:testhome:later-call:1:$STAMP" --until 2099-02-03
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:check-c:1:$STAMP" "is this still open?" --action recheck
  : > "$home/page.log"
  arm_listener "$home"
  out=$(FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome)
  grep -q '^wait --session testhome ' "$home/page.log" \
    || fail "the listener did not use wait --json: $(cat "$home/page.log")"
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "wait events never reached the answers intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "wait events were not autohandled: $out"
  show=$(tasks_in "$home" show pick-route --full)
  assert_contains "$show" "state: done" "wait answer did not close the decision: $show"
  assert_contains "$show" "Answer: A" "wait answer lost the selected answer: $show"
  item=$(page_item "$home" "fm:testhome:pick-route:1:$STAMP")
  [ "$(jq -r '.status' <<<"$item")" = closed ] || fail "wait answer left its page item open: $item"
  [ "$(jq -r '.acknowledged' <<<"$item")" = true ] || fail "wait answer was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait answer ack lost the responseId: $item"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "wait backlog answer did not release work-a: $show"
  [ "$(jq -r '.status' <<<"$(page_item "$home" "fm:testhome:work-a:1:$STAMP")")" = closed ] \
    || fail "wait backlog answer left work-a open"
  show=$(tasks_in "$home" show later-call --full)
  assert_contains "$show" "hold_until: 2099-02-03" "wait snooze event did not defer later-call: $show"
  item=$(page_item "$home" "fm:testhome:later-call:1:$STAMP")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] || fail "wait snooze was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait snooze ack lost the responseId: $item"
  [ -f "$home/state/reconcile-requests/check-c.request" ] \
    || fail "wait recheck event did not file a reconcile request"
  item=$(page_item "$home" "fm:testhome:check-c:1:$STAMP")
  [ "$(jq -r '.status' <<<"$item")" = open ] || fail "wait recheck closed check-c instead of keeping it open: $item"
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] || fail "wait recheck was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait recheck ack lost the responseId: $item"
  pass "wait --json events carry answer, snooze, and recheck triggers back through the listener"
}

inbox_notes() {  # <home>: every note body, handled or not
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    "$ROOT/bin/fm-inbox.sh" list
}

# Make <home> a second mate named mate whose main home closed its session.
close_home() {  # <home>: prints the main home
  local main
  main=$(make_home "$(basename "$1")-main")
  printf 'mate\n' > "$1/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$main" > "$1/.fm-secondmate-parent"
  printf 'kind=secondmate\nexited_at=100\n' > "$main/state/mate.idle-exit"
  printf '%s\n' "$main"
}

# Answers to a closed home are recorded there, queue nothing that would start
# its session, and reach the main home only when they leave work to do.
test_answers_to_a_closed_home_are_applied_without_its_session() {
  local home main task notes capture before
  home=$(page_home closed-home)
  main=$(close_home "$home")
  for task in now-a text-b later-c done-d; do
    captain "$home" hold "$task" --title "Title of $task" --reason "captain must decide $task" --repo sample \
      --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:now-a:1:$STAMP" "Do it now"
  page_cli "$home" answer "fm:testhome:text-b:1:$STAMP" "use the blue one"
  FAKE_QUARTERDECK_ACTION=backlog page_cli "$home" answer "fm:testhome:later-c:1:$STAMP" "queue it"
  page_cli "$home" answer "fm:testhome:done-d:1:$STAMP" "Done"
  rm -f -- "$home/state/.wake-queue"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  for task in now-a text-b later-c done-d; do
    [ "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" = closed ] || fail "the answer to $task was not applied"
  done
  assert_contains "$(tasks_in "$home" show text-b --full)" "Answer: use the blue one" "the closed home's record lacks the answer"
  [ ! -s "$home/state/.wake-queue" ] || fail "the closed home was woken: $(cat "$home/state/.wake-queue")"
  assert_not_contains "$(inbox_notes "$home")" "Quarterdeck" "the closed home's own inbox took the answer"
  notes=$(inbox_notes "$main")
  assert_contains "$notes" "second mate mate" "the main home is not told whose answer it is: $notes"
  assert_contains "$notes" "now-a - Title of now-a" "Do it now never reached the main home: $notes"
  assert_contains "$notes" "use the blue one" "free text never reached the main home: $notes"
  assert_not_contains "$notes" later-c "a backlog answer needs nobody: $notes"
  assert_not_contains "$notes" done-d "Done needs nobody: $notes"
  [ -f "$main/state/mate.idle-exit" ] || fail "applying an answer opened the closed home"

  # The session comes back and another listener sees the same capture.
  capture=$(find "$home/state" -type f -name '*.result' -exec grep -l 'use the blue one' {} + | head -n 1)
  [ -n "$capture" ] || fail "no capture was kept to replay"
  before=$(tasks_in "$home" show text-b --full)
  replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "$notes" "$(inbox_notes "$main")" "a replay in the closed home told the main home twice"
  rm -f -- "$main/state/mate.idle-exit"
  replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "$before" "$(tasks_in "$home" show text-b --full)" "the returning session applied the answer again"
  assert_equals "$notes" "$(inbox_notes "$main")" "the returning session told the main home again"
  assert_not_contains "$(inbox_notes "$home")" "blue one" "the returning session was handed the answer again"
  pass "an answer to a closed home is applied once, without its session, and work reaches the main home"
}

# The call the main home's idle tick makes: the listener outlives its bounded
# caller, a second call adds no second listener, and an answer given later is
# applied with nothing else running in the home.
test_a_started_listener_serves_a_closed_home() {
  local home key i=0
  home=$(page_home closed-listen)
  key=fm:testhome:pick-route:1:$STAMP
  close_home "$home" >/dev/null
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  captain "$home" hold pick-route --title "Pick a route" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  export FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1
  rm -f -- "$home/state/.wake-queue"
  for _ in 1 2; do
    page_env "$home" fm_run_timed 15 env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-quarterdeck.sh" listen --start >/dev/null \
      || fail "the listener did not start"
  done
  unset FM_QUARTERDECK_WAIT_SECONDS FM_QUARTERDECK_POLL_SECONDS
  page_cli "$home" answer "$key" north
  while [ "$(item_status "$home" "$key")" != closed ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(tasks_in "$home" show pick-route --full)" "Answer: north" "the started listener did not apply the answer"
  [ ! -s "$home/state/.wake-queue" ] || fail "the closed home was woken: $(cat "$home/state/.wake-queue")"
  pass "a listener started for a closed home applies a later answer by itself"
}

test_a_closed_home_whose_main_home_cannot_be_told_falls_back() {
  local home main
  home=$(page_home closed-untold)
  main=$(close_home "$home")
  captain "$home" hold pick-route --title "Pick a route" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer "fm:testhome:pick-route:1:$STAMP" north
  : > "$main/state/inbox"
  rm -f -- "$home/state/.wake-queue"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show pick-route --full)" "Answer: north" "the answer was not recorded"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "procevent quarterdeck quarterdeck-testhome" \
    "an answer nobody was told about did not fall back to this home's own wake"
  pass "an answer the main home cannot be told about opens the closed home instead"
}

# A notice reply already handed to the main home is not handed over again by
# the session that comes back before the notice is closed.
test_a_closed_homes_notice_reply_is_handed_over_once() {
  local home main caps="wait response result-text" key=fm-news:testhome:crash
  home=$(page_home closed-notice)
  main=$(close_home "$home")
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Fix it"
  cp "$home/fakebin/firstmate-quarterdeck" "$home/page-command"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\${1:-}" in ack) [ "\${2:-}" = --help ] || exit 1 ;; esac
exec "$home/page-command" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(inbox_notes "$main")" "Fix it" "the reply never reached the main home"
  [ "$(item_status "$home" "$key")" = answered ] || fail "the fixture did not leave the notice unacknowledged"
  rm -f -- "$main/state/mate.idle-exit" "$home/once.done"
  mv -- "$home/page-command" "$home/fakebin/firstmate-quarterdeck"
  FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ "$(item_status "$home" "$key")" = closed ] || fail "the returning session did not close the notice"
  assert_not_contains "$(inbox_notes "$home")" "Fix it" "the returning session was handed the same reply"
  pass "a notice reply taken while a home is closed is not handed over again when it opens"
}

# What the captain does on one of this home's own notices reaches firstmate as
# one instruction that carries the notice, and the notice closes.
test_what_the_captain_does_on_a_notice_reaches_firstmate() {
  local home caps arrives notes id item
  for arrives in '' 1; do
    caps="wait response result-text"
    home=$(page_home "notices${arrives:-0}")
    for id in crash later check other; do
      printf 'Body of %s.\n' "$id" | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi "$id" "Title of $id" \
        || fail "could not post the notice $id"
    done
    printf 'Not ours.\n' | page_env "$home" "$home/fakebin/firstmate-quarterdeck" add fm-news:otherhome:x \
      --session testhome --kind info --title "Someone else's" --body -
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:testhome:crash "You need to fix this problem!"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" snooze fm-news:testhome:later --until 2099-02-03
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:testhome:check "Check if this is still open" --action recheck
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:otherhome:x "hello"
    : > "$home/page.log"
    arm_listener "$home"
    FAKE_QUARTERDECK_ARRIVES_IN_WAIT=$arrives FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    notes=$(inbox_notes "$home")
    [ "$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | wc -l)" -eq 3 ] || fail "three replies did not make three notes: $notes"
    assert_contains "$notes" "The captain's words: You need to fix this problem!" "the reply on a notice never reached firstmate: $notes"
    assert_contains "$notes" "Title of crash" "the instruction does not name its notice: $notes"
    assert_contains "$notes" "Body of crash." "the instruction lost the notice's body: $notes"
    assert_contains "$notes" "until 2099-02-03" "the snooze on a notice never reached firstmate: $notes"
    assert_contains "$notes" "asked on Quarterdeck for this notice to be checked again" "the re-check on a notice never reached firstmate: $notes"
    [ "$(grep -c "$(printf '\tcheck\tinbox:')" "$home/state/.wake-queue")" -eq 3 ] || fail "the notes did not wake firstmate once each"
    for id in crash later check; do
      item=$(page_item "$home" "fm-news:testhome:$id")
      jq -e '.status == "closed" and (.result | length) > 0 and .ackedResponse == .responseId' <<<"$item" >/dev/null \
        || fail "the notice $id was not acknowledged, given a result, and closed: $item"
    done
    [ "$(jq -r .status <<<"$(page_item "$home" fm-news:testhome:other)")" = open ] || fail "a notice nobody touched was closed"
    [ "$(jq -r .status <<<"$(page_item "$home" fm-news:otherhome:x)")" = answered ] || fail "another home's notice was taken"
  done
  pass "a reply, snooze, or re-check on a notice reaches firstmate with the notice, and the notice closes"
}

turn_wait() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-turn-wait.sh" "$@" 2>&1
}

open_items() {  # <home>
  jq '[.[] | select(.status != "closed" and .status != "resolved")] | length' "$1/page.json"
}

test_a_question_a_turn_ends_on_is_one_item() {
  local home out item
  home=$(page_home turn-wait)
  out=$(turn_wait "$home" on ask-route) && fail "a question nobody recorded was accepted"
  assert_contains "$out" "record the question first with hold" "the refusal does not say how to record it: $out"
  # Simulate an older incomplete hold created before Quarterdeck was enabled.
  mv "$home/config/quarterdeck" "$home/config/quarterdeck.off"
  captain "$home" hold ask-route --title "Pick a route" --reason "North or south?" --repo sample \
    --option "north => faster" >/dev/null || fail "hold failed"
  mv "$home/config/quarterdeck.off" "$home/config/quarterdeck"
  out=$(turn_wait "$home" on ask-route) && fail "a question without options and a recommendation was accepted"
  assert_contains "$out" "at least two --option values and a --recommend value" "the refusal does not name what is missing: $out"
  captain "$home" hold ask-route --reason "North or south?" --option "north => faster" --option "south => cheaper" \
    --recommend "north, because time matters more" >/dev/null || fail "completing the question failed"
  turn_wait "$home" on ask-route >/dev/null || fail "a complete question was refused"
  # Asking it again on a later turn, even after the page lost it.
  turn_wait "$home" on ask-route >/dev/null || fail "the question could not be declared again"
  [ "$(open_items "$home")" = 1 ] || fail "one question made more than one item: $(cat "$home/page.json")"
  rm -f "$home/page.json"
  turn_wait "$home" on ask-route >/dev/null || fail "the question could not be declared after the page lost it"
  item=$(page_item "$home" "fm:testhome:ask-route:1:$STAMP")
  [ "$(jq -c .options <<<"$item")" = '["north","south"]' ] || fail "the item lost its options: $item"
  assert_contains "$(jq -r .body <<<"$item")" "north, because time matters more" "the item lost its recommendation: $item"

  # An answer in chat has to be recorded before the session moves on.
  out=$(turn_wait "$home" nothing) && fail "an open question was dropped without its answer"
  assert_contains "$out" "still waiting on the captain: ask-route" "the refusal does not name the question: $out"
  printf 'north\n' > "$home/answer.txt"
  captain "$home" answer ask-route --decision-file "$home/answer.txt" --source "captain chat" >/dev/null || fail "recording the chat answer failed"
  [ "$(open_items "$home")" = 0 ] || fail "the chat answer left the item open: $(cat "$home/page.json")"
  turn_wait "$home" nothing >/dev/null || fail "an answered question still held the session"
  pass "a question a turn ends on is one complete item, and a chat answer closes it"
}

test_a_declared_question_answered_on_the_page_reaches_the_session() {
  local home show
  home=$(page_home turn-wait-page)
  captain "$home" hold ask-route --title "Pick a route" --reason "North or south?" --repo sample \
    --option north --option south --recommend north >/dev/null || fail "hold failed"
  ! bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$home/state" \
    || fail "the fixture home already needs a watcher"
  turn_wait "$home" on ask-route >/dev/null || fail "a complete question was refused"
  bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$home/state" \
    || fail "an idle home that asked a question has nothing listening for its answer"
  page_cli "$home" answer "fm:testhome:ask-route:1:$STAMP" south
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show ask-route --full)
  assert_contains "$show" "Answer: south" "the page answer was not recorded: $show"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "procevent quarterdeck quarterdeck-testhome" \
    "the page answer did not wake the session"
  turn_wait "$home" nothing >/dev/null || fail "a question answered on the page still held the session"
  pass "a declared question answered on the page reaches the session and stops being asked"
}

test_a_relayed_secondmate_question_stays_one_item() {
  local home mate out
  home=$(page_home turn-wait-main)
  mate=$(page_home turn-wait-mate 'home-id=matehome')
  printf 'home=%s\n' "$mate" > "$home/state/mate.meta"
  captain "$mate" hold ask-mate --title "Mate asks" --reason "Yes or no?" --repo sample \
    --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  turn_wait "$home" on mate/ask-mate >/dev/null || fail "a question the secondmate published was refused"
  [ ! -s "$home/page.json" ] || [ "$(open_items "$home")" = 0 ] || fail "relaying the question made a second item"
  rm -f "$mate/config/quarterdeck"
  out=$(turn_wait "$home" on mate/ask-mate) && fail "a question on no page was accepted"
  assert_contains "$out" "hold its question in this home" "the refusal does not say where to ask it: $out"
  pass "a question relayed from a secondmate's own page stays one item"
}

test_a_notice_reply_is_kept_until_it_is_handed_over() {
  local home caps="wait response result-text" key=fm-news:testhome:crash
  home=$(page_home notice-retry)
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Fix it"
  # A file where the inbox directory belongs: the note cannot be written.
  : > "$home/state/inbox"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ "$(jq -r '"\(.status) \(.acknowledged)"' <<<"$(page_item "$home" "$key")")" = "answered false" ] \
    || fail "a reply that was not handed over was acknowledged or closed"
  rm -f -- "$home/state/inbox"
  rm -f -- "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -d "$home/state/inbox" ] || fail "a failed hand-over was retried before the retry time"
  rm -f -- "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(inbox_notes "$home")" "Fix it" "the retry did not hand the reply over"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] || fail "the retried reply left its notice open"
  pass "a notice reply that could not be handed over stays on the page and is retried"
}

test_wait_event_fields_take_precedence_and_bare_array_still_works() {
  local home key_ans key_snz out
  home=$(page_home wait-precedence)
  key_ans="fm:testhome:pick-ev:1:$STAMP"
  key_snz="fm:testhome:later-ev:1:$STAMP"
  captain "$home" hold pick-ev --title "Pick ev" --reason "captain must pick" --repo sample --option A --option B --recommend A >/dev/null \
    || fail "hold pick-ev failed"
  captain "$home" hold later-ev --title "Later ev" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold later-ev failed"

  # Event-level trigger, responseId, answer, answeredAt, and snoozedUntil take
  # precedence over the nested item's fields.
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\$1 \${2:-}" in
  "wait --help") exit 0 ;;
  "list "*) printf '{"count":0,"items":[]}\n'; exit 0 ;;
esac
cat <<'JSON'
{"session":"testhome","timedOut":false,"events":[
  {"trigger":"answer","key":"$key_ans","responseId":"ev-resp-1","answer":"event-choice","answeredAt":"2026-01-02T05:00:00Z",
   "item":{"key":"$key_ans","status":"open","answer":"item-choice","answeredAt":"2026-01-02T04:00:00Z","acknowledged":false,"responseId":"item-resp-1","snoozedUntil":"2099-01-01"}},
  {"trigger":"snooze","key":"$key_snz","responseId":"ev-resp-2","snoozedUntil":"2099-05-06",
   "item":{"key":"$key_snz","status":"open","snoozedUntil":"2099-01-01","responseId":"item-resp-2"}}
]}
JSON
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  out=$(PATH="$home/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$home" --state "$home/state" --config "$home/config") \
    || fail "poll failed on wait events with precedence overrides: $out"
  [ "$(jq -r '.items | length' <<<"$out")" = 2 ] || fail "expected 2 items from wait events: $out"
  [ "$(jq -r '.items[0] | [.trigger,.answer,.answeredAt,.responseId] | join("|")' <<<"$out")" \
    = "answer|event-choice|2026-01-02T05:00:00Z|ev-resp-1" ] \
    || fail "event fields did not take precedence on answer event: $out"
  [ "$(jq -r '.items[1] | [.trigger,.snoozedUntil,.responseId] | join("|")' <<<"$out")" \
    = "snooze|2099-05-06|ev-resp-2" ] \
    || fail "event fields did not take precedence on snooze event: $out"

  # Bare JSON array from list --json is still accepted.
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\$1 \${2:-}" in
  "wait --help") exit 2 ;;
esac
cat <<'JSON'
[{"key":"$key_ans","status":"answered","answer":"bare-choice","answeredAt":"2026-01-02T06:00:00Z","acknowledged":false,"responseId":"bare-resp"}]
JSON
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  out=$(PATH="$home/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$home" --state "$home/state" --config "$home/config") \
    || fail "poll failed on bare array: $out"
  [ "$(jq -r '.items[0] | [.trigger,.answer,.answeredAt,.responseId] | join("|")' <<<"$out")" \
    = "answer|bare-choice|2026-01-02T06:00:00Z|bare-resp" ] \
    || fail "bare array item was not read cleanly: $out"
  pass "wait event fields take precedence over item fields, and bare arrays still work"
}

test_list_read_recheck_and_later_use_per_response_ids() {
  local home caps key item show wait_out
  caps="action actions snooze wait response"

  # Recheck at T1 followed by Later at T2 on the same item, read through list:
  # item.responseId is T2, so recheck must ack T1 and leave Later for the next pass.
  home=$(page_home recheck-then-later)
  key="fm:testhome:both-a:1:$STAMP"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold both-a --title "Both A" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold both-a failed"
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T04:00:01Z \
    page_cli "$home" answer "$key" "still open?" --action recheck
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T04:00:02Z \
    page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ -f "$home/state/reconcile-requests/both-a.request" ] || fail "recheck-then-Later lost the re-check request"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] \
    || fail "recheck-then-Later acked the wrong response id; recheck stayed unacked: $item"
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = false ] \
    || fail "recheck-then-Later prematurely acked the snooze: $item"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show both-a --full)
  assert_contains "$show" "hold_until: 2099-02-03" "recheck-then-Later never applied the Later snooze: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] || fail "Later was not acknowledged on pass 2: $item"
  wait_out=$(FAKE_QUARTERDECK_CAPS=$caps page_env "$home" "$home/fakebin/firstmate-quarterdeck" wait --session testhome --json)
  [ "$(jq -r '.events | length' <<<"$wait_out")" = 0 ] \
    || fail "recheck-then-Later left pending wait events: $wait_out"

  # Later at T1 followed by recheck at T2 on the same item:
  # recheck acks T2 first, then Later must ack T1 (not item.responseId T2).
  home=$(page_home later-then-recheck)
  key="fm:testhome:both-b:1:$STAMP"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold both-b --title "Both B" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold both-b failed"
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T05:00:01Z \
    page_cli "$home" snooze "$key" --until 2099-03-04
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T05:00:02Z \
    page_cli "$home" answer "$key" "still open?" --action recheck
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ -f "$home/state/reconcile-requests/both-b.request" ] || fail "Later-then-recheck lost the re-check request"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] || fail "Later-then-recheck did not ack recheck: $item"
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = false ] || fail "Later-then-recheck prematurely acked snooze: $item"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show both-b --full)
  assert_contains "$show" "hold_until: 2099-03-04" "Later-then-recheck never applied the Later snooze: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] \
    || fail "Later-then-recheck acked the wrong response id; snooze stayed unacked: $item"
  wait_out=$(FAKE_QUARTERDECK_CAPS=$caps page_env "$home" "$home/fakebin/firstmate-quarterdeck" wait --session testhome --json)
  [ "$(jq -r '.events | length' <<<"$wait_out")" = 0 ] \
    || fail "Later-then-recheck left pending wait events: $wait_out"
  pass "list-read re-check and Later on the same item each acknowledge their own response id"
}

test_isolation_blocks_real_ledger_and_detects_outside_writes() {
  local home sub_guard sub_log cli out probe qd aa xdg fake_home err lib_env
  home=$(page_home isolation)
  sub_guard="$TMP_ROOT/sub-guardbin"
  sub_log="$TMP_ROOT/sub-guard.log"
  install_guard_bin "$sub_guard" "$sub_log"

  # Without the fixture fakebin on PATH, both CLI names and serve hit the
  # fail-closed guard rather than reaching any real host binary or port 4380.
  captain "$home" hold guard-call --title "Guard call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed for isolation guard check"
  for cli in firstmate-quarterdeck attention-axi; do
    printf 'home-id=testhome\ncli=%s\nport=1\n' "$cli" > "$home/config/quarterdeck"
    rm -rf "$home/state/quarterdeck/items"
    : > "$sub_log"
    if out=$(PATH="$sub_guard:$PATH" QUARTERDECK_HOME="$home/ledger" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      "$ROOT/bin/fm-quarterdeck.sh" publish guard-call 2>&1); then
      fail "publish without fakebin should have been blocked by the isolation guard ($cli): $out"
    fi
    assert_contains "$(cat "$sub_log")" "$cli " \
      "isolation guard did not intercept $cli when fakebin was omitted from PATH"
  done

  : > "$sub_log"
  if out=$(PATH="$sub_guard:$PATH" QUARTERDECK_HOME='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-quarterdeck.sh" serve 2>&1); then
    fail "serve without fakebin should have been blocked by the isolation guard: $out"
  fi
  assert_contains "$(cat "$sub_log")" "systemctl " \
    "isolation guard did not intercept serve when fakebin was omitted from PATH"

  # A default page_home running serve uses its fakebin stubs and port=1, never
  # reaching the shared port 4380 server or the host guard.
  home=$(page_home isolation-serve)
  if quarterdeck "$home" serve >/dev/null 2>&1; then
    fail "default page_home serve unexpectedly succeeded against a live server"
  fi

  # Prove the outside-write check passes for writes inside QUARTERDECK_HOME and
  # fails when anything lands in ATTENTION_AXI_HOME, XDG_DATA_HOME, or HOME.
  probe="$TMP_ROOT/leak-probe"
  qd="$probe/quarterdeck"
  aa="$probe/attention-axi"
  xdg="$probe/xdg-data"
  fake_home="$probe/user-home"
  mkdir -p "$qd" "$xdg" "$fake_home"
  : > "$qd/ledger.db"
  check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" \
    || fail "check rejected a write inside QUARTERDECK_HOME"

  mkdir -p "$aa"
  : > "$aa/events.jsonl"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to ATTENTION_AXI_HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$aa/events.jsonl" "check failure did not name the ATTENTION_AXI_HOME leak: $err"
  rm -rf "$aa"

  mkdir -p "$xdg/firstmate-quarterdeck"
  : > "$xdg/firstmate-quarterdeck/ledger.db"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to XDG_DATA_HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$xdg/firstmate-quarterdeck/ledger.db" "check failure did not name the XDG_DATA_HOME leak: $err"
  rm -rf "$xdg/firstmate-quarterdeck"

  mkdir -p "$fake_home/.local/share/firstmate-quarterdeck"
  : > "$fake_home/.local/share/firstmate-quarterdeck/ledger.db"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$fake_home/.local/share/firstmate-quarterdeck/ledger.db" \
    "check failure did not name the HOME leak: $err"

  # Every test suite sourcing tests/lib.sh overrides ambient ledger env vars to
  # temporary paths so no suite can write to an operator's real ledger.
  lib_env=$(QUARTERDECK_HOME=/host/real/qd ATTENTION_AXI_HOME=/host/real/aa \
    FM_QUARTERDECK_RUNTIME_DIR=/host/real/rt FM_ATTENTION_RUNTIME_DIR=/host/real/rt \
    ATTENTION_AXI_WEB_PORT=4380 QUARTERDECK_WEB_PORT=4380 \
    bash -c '. "$1" && printf "%s\n%s\n%s\n%s\n%s\n%s\n" "$QUARTERDECK_HOME" "$ATTENTION_AXI_HOME" "$FM_QUARTERDECK_RUNTIME_DIR" "$FM_ATTENTION_RUNTIME_DIR" "$ATTENTION_AXI_WEB_PORT" "$QUARTERDECK_WEB_PORT"' \
    _ "$ROOT/tests/lib.sh") || fail "tests/lib.sh failed to isolate quarterdeck env vars"
  case "$lib_env" in
    */host/real/*|*4380*) fail "tests/lib.sh leaked ambient quarterdeck ledger/server env: $lib_env" ;;
  esac
  pass "isolation guard blocks host CLIs/server, detects writes outside QUARTERDECK_HOME, and lib.sh isolates all suites"
}

test_raised_at_is_passed_when_supported_and_omitted_when_unsupported_or_unknown() {
  local home key item
  home=$(page_home raised-at-supported)
  key="fm:testhome:pick-route:1:$STAMP"

  # 1. Command declares --raised-at: every post passes the hold's own recorded time.
  FAKE_QUARTERDECK_CAPS='action actions snooze raised-at' \
    captain "$home" hold pick-route --title "Pick a route" --repo demo --reason "Which way?" --option north --option south --recommend north >/dev/null \
    || fail "hold failed when command supports --raised-at"
  item=$(page_item "$home" "$key")
  assert_equals "$FM_CAPTAIN_HOLD_NOW" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "publish did not send the hold's recorded timestamp via --raised-at: $item"
  grep -F -- "--raised-at $FM_CAPTAIN_HOLD_NOW" "$home/page.log" >/dev/null \
    || fail "add invocation did not pass --raised-at $FM_CAPTAIN_HOLD_NOW"

  # 2. Command does NOT declare --raised-at: posts cleanly without the flag.
  home=$(page_home raised-at-unsupported)
  FAKE_QUARTERDECK_CAPS='action actions snooze' \
    captain "$home" hold pick-route --title "Pick a route" --repo demo --reason "Which way?" --option north --option south --recommend north >/dev/null \
    || fail "hold failed when command does not support --raised-at"
  item=$(page_item "$home" "$key")
  assert_equals "Pick a route" "$(jq -r '.title // empty' <<<"$item")" \
    "item was not posted when --raised-at is unsupported"
  assert_equals "" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "raisedAt was set although the command does not support --raised-at"
  ! grep -F -- '--raised-at' "$home/page.log" >/dev/null \
    || fail "add passed --raised-at to a command that does not declare it"

  # 3. Command declares --raised-at, but the hold recorded no timestamp: omit --raised-at; never invent one.
  home=$(page_home raised-at-unknown)
  cat > "$home/data/backlog.md" <<'EOF'
# Backlog

## In flight

## Queued
- [ ] legacy-hold - Legacy hold without timestamp (kind: captain, repo: demo, hold: "Needs a choice", hold-kind: captain)

## Done
EOF
  FAKE_QUARTERDECK_CAPS='action actions snooze raised-at' quarterdeck "$home" sync >/dev/null \
    || fail "sync failed for a hold with unknown raised time"
  item=$(page_item "$home" "fm:testhome:legacy-hold:1:0")
  assert_equals "Legacy hold without timestamp" "$(jq -r '.title // empty' <<<"$item")" \
    "legacy hold without timestamp was not published"
  assert_equals "" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "raisedAt was invented when the hold recorded no timestamp: $item"
  ! grep -F -- '--raised-at' "$home/page.log" >/dev/null \
    || fail "add passed --raised-at when the hold's raised time was unknown"

  pass "publish and sync pass --raised-at when supported and known, and omit it when unsupported or unknown"
}

test_new_hold_requires_declaration_when_quarterdeck_flag_present() {
  local home out show item
  home=$(page_home require-declaration)

  # 1. Missing task without --needs or --option: refused before creating the row.
  if out=$(captain "$home" hold brand-new --title "Paused thing" --reason "waiting until next week" --repo sample 2>&1); then
    fail "undeclared new hold on missing task succeeded with quarterdeck present: $out"
  fi
  assert_contains "$out" "--needs action" "refusal did not name --needs action: $out"
  assert_contains "$out" "--option" "refusal did not name --option: $out"
  assert_contains "$out" "--recommend" "refusal did not name --recommend: $out"
  assert_contains "$out" "--separate-question" "refusal did not explain --separate-question: $out"
  assert_contains "$out" "fm-captain-hold.sh pause" "refusal did not point to pause: $out"
  if tasks_in "$home" show brand-new --full >/dev/null 2>&1; then
    fail "refused undeclared hold still created task brand-new"
  fi
  [ ! -e "$home/page.json" ] || [ -z "$(page_item "$home" "fm:testhome:brand-new:1:$STAMP")" ] \
    || fail "refused undeclared hold published a page item"

  # 1b. Decision without two options or without --recommend: refused before creating the row (also under --check).
  if out=$(captain "$home" hold dec-no-opts --title "Dec" --reason "Pick one" --repo sample --needs decision 2>&1); then
    fail "decision hold with no options succeeded: $out"
  fi
  assert_contains "$out" "at least two --option values and a --recommend value" "refusal did not reuse ready check: $out"
  assert_contains "$out" "--document" "refusal did not mention --document: $out"
  assert_contains "$out" "Example: bin/fm-captain-hold.sh hold" "refusal did not print example command: $out"
  ! tasks_in "$home" show dec-no-opts --full >/dev/null 2>&1 || fail "refused decision hold created task"
  if out=$(captain "$home" hold dec-one-opt --title "Dec" --reason "Pick one" --repo sample --option A --recommend A 2>&1); then
    fail "decision hold with one option succeeded: $out"
  fi
  assert_contains "$out" "at least two --option values" "one-option refusal did not name missing options: $out"
  if out=$(captain "$home" hold dec-no-rec --title "Dec" --reason "Pick one" --repo sample --option A --option B 2>&1); then
    fail "decision hold without --recommend succeeded: $out"
  fi
  assert_contains "$out" "a --recommend value" "no-recommend refusal did not name --recommend: $out"
  if out=$(captain "$home" hold dec-check --reason "Pick one" --needs decision --check 2>&1); then
    fail "--check accepted decision without options or recommend: $out"
  fi

  # 1c. Local file or folder under data/ in reason, option, consequence, or recommendation.
  mkdir -p "$home/data/review-pack/subdir"
  printf '# Review\n' > "$home/data/review-pack/report.md"
  if out=$(captain "$home" hold ref-file --title "Review" --reason "See data/review-pack/report.md and decide." \
    --repo sample --option A --option B --recommend A 2>&1); then
    fail "unattached local file under data/ in reason was accepted: $out"
  fi
  assert_contains "$out" "data/review-pack/report.md" "refusal did not name unattached file: $out"
  assert_contains "$out" "--document" "file refusal did not mention --document: $out"
  assert_contains "$out" "--separate-question" "file refusal did not mention --separate-question: $out"
  ! tasks_in "$home" show ref-file --full >/dev/null 2>&1 || fail "refused local-file hold created task"
  if out=$(captain "$home" hold ref-file --reason "See data/review-pack/report.md" --option A --option B --recommend A --check 2>&1); then
    fail "--check accepted unattached local file under data/: $out"
  fi
  for flag_pair in "--option|Use data/review-pack/report.md" "--option|A => updates data/review-pack/report.md" "--recommend|Follow data/review-pack/report.md"; do
    if [ "${flag_pair%%|*}" = "--option" ]; then
      if captain "$home" hold ref-in-field --title "Review" --reason "Which?" --repo sample \
        "${flag_pair%%|*}" "${flag_pair#*|}" --option "Other" --recommend "Other" >/dev/null 2>&1; then
        fail "unattached data/ file accepted in $flag_pair"
      fi
    else
      if captain "$home" hold ref-in-field --title "Review" --reason "Which?" --repo sample \
        --option A --option B --recommend "${flag_pair#*|}" >/dev/null 2>&1; then
        fail "unattached data/ file accepted in $flag_pair"
      fi
    fi
  done
  if out=$(captain "$home" hold ref-dir --title "Review" --reason "Check data/review-pack/subdir for answers." \
    --repo sample --option A --option B --recommend A 2>&1); then
    fail "local folder under data/ was accepted: $out"
  fi
  assert_contains "$out" "folders cannot be attached" "folder refusal did not say folders cannot be attached: $out"
  # Attaching the file with --document allows it; non-existent path is not refused.
  captain "$home" hold ref-file --title "Review" --reason "See data/review-pack/report.md and data/no-such/file.md." \
    --repo sample --option A --option B --recommend A \
    --document "markdown:Review report=$home/data/review-pack/report.md" >/dev/null \
    || fail "attached data/ file or non-existent path was refused"
  # Multiple questions sharing an origin: one hold per question with --separate-question.
  captain "$home" hold ref-file-q2 --title "Second question" --origin ref-file --separate-question \
    --reason "Second choice?" --repo sample --option X --option Y --recommend X >/dev/null \
    || fail "second question with --separate-question was refused"

  # 2. Existing unheld open task without --needs or --option: refused before writing anything.
  (cd "$home" && tasks-axi add existing-work "Existing work" --kind ship --repo sample --body "Original work body.") >/dev/null \
    || fail "could not add existing-work"
  if out=$(captain "$home" hold existing-work --reason "waiting on another PR" 2>&1); then
    fail "undeclared new hold on existing task succeeded with quarterdeck present: $out"
  fi
  assert_contains "$out" "--needs action" "refusal on existing task did not name --needs action: $out"
  assert_contains "$out" "fm-captain-hold.sh pause" "refusal on existing task did not point to pause: $out"
  show=$(tasks_in "$home" show existing-work --full)
  assert_contains "$show" "held: no" "refused hold still held existing-work: $show"
  assert_contains "$show" 'hold_kind: "-"' "refused hold set hold_kind on existing-work: $show"
  assert_contains "$show" "body: Original work body." "refused hold modified the body of existing-work: $show"

  # 3. Existing parked task without --needs or --option: refused and stays parked untouched.
  captain "$home" pause existing-work --reason "paused in queue" >/dev/null || fail "pause failed"
  if out=$(captain "$home" hold existing-work --reason "still waiting" 2>&1); then
    fail "undeclared hold over parked task succeeded: $out"
  fi
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show existing-work --full)
  assert_contains "$show" "hold_kind: parked" "refused hold changed hold_kind on parked task: $show"
  assert_contains "$show" 'hold_reason: "paused in queue"' "refused hold changed reason on parked task: $show"

  # 4. --needs decision (with options + recommend), --needs action, and --option + --recommend all succeed.
  captain "$home" hold ask-dec --title "Ask decision" --reason "paused or proceed?" --repo sample \
    --needs decision --option proceed --option pause --recommend proceed >/dev/null || fail "hold with --needs decision failed"
  show=$(tasks_in "$home" show ask-dec --full)
  assert_contains "$show" "hold_kind: captain" "ask-dec was not held for captain: $show"
  assert_contains "$show" "Captain hold needs: decision" "ask-dec lost Captain hold needs: $show"
  [ "$(jq -r '.kind' <<<"$(page_item "$home" "fm:testhome:ask-dec:1:$STAMP")")" = question ] \
    || fail "ask-dec did not publish as kind question"

  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold ask-act --title "Ask action" --reason "plug in the key" \
    --repo sample --needs action >/dev/null || fail "hold with --needs action failed"
  show=$(tasks_in "$home" show ask-act --full)
  assert_contains "$show" "Captain hold needs: action" "ask-act lost Captain hold needs: $show"
  [ "$(jq -r '.kind' <<<"$(page_item "$home" "fm:testhome:ask-act:1:$STAMP")")" = action ] \
    || fail "ask-act did not publish as kind action"

  captain "$home" hold ask-opt --title "Ask option" --reason "paused until chosen" --repo sample \
    --option ship --option wait --recommend ship >/dev/null || fail "hold with --option failed"
  item=$(page_item "$home" "fm:testhome:ask-opt:1:$STAMP")
  [ "$(jq -r '.kind' <<<"$item")" = question ] || fail "ask-opt did not publish as question: $item"
  [ "$(jq -c '.options' <<<"$item")" = '["ship","wait"]' ] || fail "ask-opt lost options: $item"

  # 5. Repeating an already-open captain hold keeps working without --needs or --option
  # (both active and date-expired captain holds).
  captain "$home" hold ask-dec --reason "updated question text" >/dev/null \
    || fail "repeating an open captain hold failed without --needs/--option"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:ask-dec:1:$STAMP")" \
    "changing the question on a repeated open captain hold did not close the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:ask-dec:2:$STAMP")")" \
    "updated question text" "repeated open captain hold did not update the page item"

  captain "$home" hold exp-call --title "Expired call" --reason "initial question" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2000-01-01 >/dev/null || fail "expired captain hold failed"
  assert_contains "$(tasks_in "$home" show exp-call --full)" "held: no" "fixture must be date-expired"
  captain "$home" hold exp-call --reason "refreshed expired question" >/dev/null \
    || fail "repeating a date-expired open captain hold failed without --needs/--option"
  assert_contains "$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show exp-call --full)" 'hold_reason: "refreshed expired question"' \
    "repeating a date-expired captain hold did not update its reason"

  # 6. With config/quarterdeck absent, behaviour is unchanged (no flags required).
  rm -f "$home/config/quarterdeck"
  captain "$home" hold no-flag-new --title "No flag" --reason "plain captain hold" --repo sample >/dev/null \
    || fail "new captain hold without --needs/--option failed when config/quarterdeck is absent"
  assert_contains "$(tasks_in "$home" show no-flag-new --full)" "hold_kind: captain" \
    "flag-absent hold did not set hold_kind: captain"
  (cd "$home" && tasks-axi add no-flag-existing "No flag existing" --kind ship --repo sample) >/dev/null \
    || fail "could not add no-flag-existing"
  captain "$home" hold no-flag-existing --reason "plain existing hold" >/dev/null \
    || fail "existing task hold without --needs/--option failed when config/quarterdeck is absent"
  assert_contains "$(tasks_in "$home" show no-flag-existing --full)" "hold_kind: captain" \
    "flag-absent hold on existing task did not set hold_kind: captain"

  pass "with config/quarterdeck new captain holds require --needs or --option, repeats stay allowed, and flag-absent is unchanged"
}

test_pause_uses_parked_hold_and_never_publishes() {
  local home out show decoded
  home=$(page_home pause-cmd)
  (cd "$home" && tasks-axi add pause-me "Queued work" --kind ship --repo sample --body "Keep this body.") >/dev/null \
    || fail "could not add pause-me"

  # 1. Pause existing open work with parentheses/semicolon reason -> encoded parked hold, no resolution, no page item.
  out=$(captain "$home" pause pause-me --reason 'Paused (waiting on dep); check later') || fail "pause failed: $out"
  assert_equals "paused: pause-me" "$out" "pause did not report paused: pause-me"
  show=$(tasks_in "$home" show pause-me --full)
  assert_contains "$show" "state: queued" "pause changed state: $show"
  assert_contains "$show" "held: yes" "pause did not hold task: $show"
  assert_contains "$show" "hold_kind: parked" "pause did not set hold_kind: parked: $show"
  assert_contains "$show" 'hold_until: "-"' "undated pause set a date: $show"
  assert_contains "$show" "body: Keep this body." "pause modified the task body: $show"
  assert_not_contains "$show" "Resolution recorded by" "pause wrote a resolution record: $show"
  assert_not_contains "$show" "Captain hold set:" "pause wrote a Captain hold set stamp: $show"
  decoded=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$decoded" 'hold_reason: "Paused (waiting on dep); check later"' \
    "pause did not encode/decode the reason cleanly: $decoded"
  [ ! -e "$home/page.log" ] || fail "pause talked to Quarterdeck: $(cat "$home/page.log")"
  [ ! -e "$home/page.json" ] || fail "pause wrote an item to Quarterdeck: $(cat "$home/page.json")"

  # 2. Repeat pause is idempotent and updates reason and --until, and later clears --until.
  out=$(captain "$home" pause pause-me --reason "Paused until June" --until 2099-06-15) || fail "dated repeat pause failed: $out"
  assert_equals "paused: pause-me" "$out" "repeat pause did not report paused: pause-me"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$show" "hold_kind: parked" "dated repeat pause lost hold_kind: parked: $show"
  assert_contains "$show" "hold_until: 2099-06-15" "dated repeat pause did not set hold_until: $show"
  assert_contains "$show" 'hold_reason: "Paused until June"' "dated repeat pause did not update reason: $show"
  assert_not_contains "$show" "Resolution recorded by" "repeat pause wrote a resolution record: $show"

  captain "$home" pause pause-me --reason "Paused without date" >/dev/null || fail "undated repeat pause failed"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$show" "hold_kind: parked" "undated repeat pause lost hold_kind: parked: $show"
  assert_contains "$show" 'hold_until: "-"' "undated repeat pause did not clear hold_until: $show"
  assert_contains "$show" 'hold_reason: "Paused without date"' "undated repeat pause did not update reason: $show"

  # 3. Refusal: missing task (must not create it).
  if out=$(captain "$home" pause no-such-task --reason "cannot pause missing" 2>&1); then
    fail "pause accepted a missing task: $out"
  fi
  assert_contains "$out" "no-such-task" "missing-task refusal did not name the task: $out"
  if tasks_in "$home" show no-such-task --full >/dev/null 2>&1; then
    fail "pause created a missing task"
  fi

  # 4. Refusal: closed task.
  (cd "$home" && tasks-axi add done-task "Done work" --kind ship --repo sample && tasks-axi "done" done-task) >/dev/null \
    || fail "could not add/close done-task"
  if out=$(captain "$home" pause done-task --reason "cannot pause closed" 2>&1); then
    fail "pause accepted a closed task: $out"
  fi
  assert_contains "$out" "already closed" "closed-task refusal did not say already closed: $out"
  show=$(tasks_in "$home" show done-task --full)
  assert_contains "$show" "state: done" "refused pause reopened done-task: $show"
  assert_contains "$show" 'hold_kind: "-"' "refused pause set hold_kind on done-task: $show"

  # 5. Refusal: open captain hold (active and date-expired); must say to answer or defer first.
  captain "$home" hold open-call --title "Open call" --reason "Which way?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold open-call failed"
  if out=$(captain "$home" pause open-call --reason "trying to pause a question" 2>&1); then
    fail "pause silently withdrew an open captain hold: $out"
  fi
  assert_contains "$out" "answer" "open-captain-hold refusal did not mention answering: $out"
  assert_contains "$out" "park" "open-captain-hold refusal did not mention parking: $out"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show open-call --full)
  assert_contains "$show" "hold_kind: captain" "refused pause overwrote open captain hold: $show"
  assert_contains "$show" 'hold_reason: "Which way?"' "refused pause overwrote captain hold reason: $show"
  [ "$(item_status "$home" "fm:testhome:open-call:1:$STAMP")" = open ] \
    || fail "refused pause closed the open captain call on the page"

  captain "$home" hold expired-call --title "Expired call" --reason "Still open question?" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2000-01-01 >/dev/null || fail "hold expired-call failed"
  if out=$(captain "$home" pause expired-call --reason "trying to pause an expired question" 2>&1); then
    fail "pause silently withdrew a date-expired open captain hold: $out"
  fi
  assert_contains "$out" "answer" "expired-captain-hold refusal did not mention answering: $out"
  assert_contains "$out" "park" "expired-captain-hold refusal did not mention parking: $out"
  assert_contains "$(tasks_in "$home" show expired-call --full)" "hold_kind: captain" \
    "refused pause overwrote date-expired captain hold"

  pass "pause holds open work as parked, repeats idempotently, never publishes, and refuses missing/closed/captain-held tasks"
}

test_undeclared_older_captain_holds_stay_published_while_parked_never_do() {
  local home item parked_count
  home=$(make_home legacy-vs-parked)
  write_fake_page "$home"

  # Create an older undeclared captain hold (no --needs, no --option) before quarterdeck is enabled,
  # and a paused task in the same home.
  captain "$home" hold legacy-q --title "Legacy question" --reason "Should we ship v2?" --repo sample >/dev/null \
    || fail "flag-absent legacy hold failed"
  (cd "$home" && tasks-axi add queued-p "Queued pause" --kind ship --repo sample) >/dev/null \
    || fail "could not add queued-p"
  captain "$home" pause queued-p --reason "waiting for bandwidth" >/dev/null || fail "pause queued-p failed"

  # Now turn on Quarterdeck and sync.
  printf 'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\n' > "$home/config/quarterdeck"
  quarterdeck "$home" sync || fail "sync failed"

  item=$(page_item "$home" "fm:testhome:legacy-q:1:$STAMP")
  [ -n "$item" ] || fail "older undeclared captain hold disappeared from the page: $(cat "$home/page.json" 2>/dev/null)"
  assert_equals "open" "$(jq -r '.status' <<<"$item")" "older undeclared captain hold was not open on the page"
  assert_equals "question" "$(jq -r '.kind' <<<"$item")" "older undeclared captain hold did not publish as question"
  assert_contains "$(jq -r '.body' <<<"$item")" "Should we ship v2?" "older undeclared hold lost its question text"

  parked_count=$(jq '[.[] | select(.key | contains(":queued-p:"))] | length' "$home/page.json")
  assert_equals "0" "$parked_count" "parked hold was published by sync: $(cat "$home/page.json")"

  quarterdeck "$home" publish queued-p || fail "publish on parked hold exited nonzero"
  parked_count=$(jq '[.[] | select(.key | contains(":queued-p:"))] | length' "$home/page.json")
  assert_equals "0" "$parked_count" "parked hold was published by direct publish: $(cat "$home/page.json")"

  # Repeating the older undeclared captain hold keeps working without --needs/--option and updates the page.
  captain "$home" hold legacy-q --reason "Should we ship v2 this week?" >/dev/null \
    || fail "repeating an older undeclared captain hold failed"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:legacy-q:1:$STAMP")" \
    "changing the question on a repeat legacy hold did not close the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:legacy-q:2:$STAMP")")" \
    "Should we ship v2 this week?" "repeating an older undeclared captain hold did not refresh the page"

  pass "older undeclared captain holds stay published and repeatable while parked holds never publish"
}

test_legacy_config_only_publishes_guards_syncs_and_precedence() {
  local home out item decision list
  home=$(make_home legacy-config-only)
  write_fake_page "$home"
  printf 'home-id=testhome\nlabel=Legacy home\nport=1\nurl=http://127.0.0.1:4888/\n' \
    > "$home/config/attention-ledger"
  [ ! -e "$home/config/quarterdeck" ] || fail "fixture should have only config/attention-ledger"

  # 1. Declaration guard, publish, url, sync, and settle all work with only config/attention-ledger.
  if out=$(captain "$home" hold undeclared --title "Undeclared" --reason "missing ask" --repo sample 2>&1); then
    fail "undeclared new hold succeeded with only config/attention-ledger: $out"
  fi
  assert_contains "$out" "--needs decision|action" "legacy config guard did not require --needs/--option: $out"

  captain "$home" hold legacy-call --title "Legacy call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed with only config/attention-ledger"
  item=$(page_item "$home" "fm:testhome:legacy-call:1:$STAMP")
  [ -n "$item" ] || fail "hold did not publish with only config/attention-ledger"
  assert_equals "Legacy home" "$(jq -r '.sessionLabel' <<<"$item")" "legacy config label was not read"
  assert_equals "http://127.0.0.1:4888/" "$(quarterdeck "$home" url)" "legacy config url was not read"

  quarterdeck "$home" sync || fail "sync failed with only config/attention-ledger"
  list=$(run_procevent "$home" list)
  assert_contains "$list" "quarterdeck-testhome" "sync with legacy config did not register listener: $list"

  # 2. Dispatcher news outbox flush accepts config/attention-ledger alone.
  mkdir -p "$home/state/dispatch/outbox"
  jq -cn '{title:"Legacy news", body:"News from legacy-only home."}' \
    > "$home/state/dispatch/outbox/legacy-item.json"
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-decision.sh" flush || fail "fm-decision.sh flush failed with only config/attention-ledger"
  [ ! -e "$home/state/dispatch/outbox/legacy-item.json" ] || fail "flush did not remove delivered outbox item"
  assert_equals "Legacy news" "$(jq -r '.title' <<<"$(page_item "$home" "fm-news:testhome:legacy-item")")" \
    "flush did not deliver news with only config/attention-ledger"

  # 3. Answer settles the item cleanly.
  decision="$home/decision.txt"
  printf 'Go ahead.\n' > "$decision"
  captain "$home" answer legacy-call --decision-file "$decision" --source "captain chat" >/dev/null || fail "answer failed"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:legacy-call:1:$STAMP")" \
    "answer did not settle item under legacy config"

  # 4. When both config/quarterdeck and config/attention-ledger exist, config/quarterdeck wins.
  printf 'home-id=testhome\nlabel=New home\nport=1\nurl=http://127.0.0.1:4999/\n' \
    > "$home/config/quarterdeck"
  assert_equals "http://127.0.0.1:4999/" "$(quarterdeck "$home" url)" \
    "config/quarterdeck did not take precedence over config/attention-ledger"
  captain "$home" hold new-call --title "New call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed with both configs"
  assert_equals "New home" "$(jq -r '.sessionLabel' <<<"$(page_item "$home" "fm:testhome:new-call:1:$STAMP")")" \
    "config/quarterdeck label did not take precedence over config/attention-ledger"

  pass "a home with only config/attention-ledger keeps publishing, guarding, flushing news, and syncing, while config/quarterdeck takes precedence when both exist"
}

test_legacy_command_and_library_wrappers() {
  local home out lib_out key
  home=$(page_home legacy-wrappers)
  captain "$home" hold wrap-call --title "Wrap call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  key="fm:testhome:wrap-call:1:$STAMP"

  # 1. bin/fm-attention.sh delegates to bin/fm-quarterdeck.sh.
  out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-attention.sh" url) \
    || fail "fm-attention.sh url failed"
  assert_equals "http://127.0.0.1:4999/" "$out" "fm-attention.sh url returned wrong value: $out"
  printf 'Wrapper news body.\n' | page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-attention.sh" fyi wrap-news "Wrap news" || fail "fm-attention.sh fyi failed"
  assert_equals "Wrap news" "$(jq -r '.title' <<<"$(page_item "$home" "fm-news:testhome:wrap-news")")" \
    "fm-attention.sh news did not publish"
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-attention.sh" result "$key" "checked via wrapper" || fail "fm-attention.sh result failed"
  assert_result_key "$home" "$key" "checked via wrapper"

  # 2. bin/fm-attention-lib.sh keeps legacy fm_attention_* helpers and FM_ATTENTION_KEY_* variables working.
  lib_out=$(bash -c '
    . "$1"
    fm_attention_parse_key "$2" || exit 1
    printf "%s|%s|%s|%s|%s|%s\n" \
      "$FM_ATTENTION_KEY_HOME" "$FM_ATTENTION_KEY_TASK" "$FM_ATTENTION_KEY_OCCURRENCE" "$FM_ATTENTION_KEY_STAMP" \
      "$(fm_attention_home_id "$3" "$3/config")" "$(fm_attention_items_dir "$3/state")"
  ' _ "$ROOT/bin/fm-attention-lib.sh" "$key" "$home") || fail "fm-attention-lib.sh failed"
  assert_equals "testhome|wrap-call|1|$STAMP|testhome|$home/state/quarterdeck/items" "$lib_out" \
    "fm-attention-lib.sh returned unexpected values: $lib_out"

  # 3. bin/fm-procevent-attention.sh delegates to bin/fm-procevent-quarterdeck.sh.
  "$ROOT/bin/fm-procevent-attention.sh" relisten || fail "fm-procevent-attention.sh relisten failed"
  printf '{"items":[],"off":true}\n' > "$home/off.json"
  "$ROOT/bin/fm-procevent-attention.sh" terminal "$home/off.json" || fail "fm-procevent-attention.sh terminal failed"
  "$ROOT/bin/fm-procevent-attention.sh" silent "$home/off.json" || fail "fm-procevent-attention.sh silent failed"
  out=$("$ROOT/bin/fm-procevent-attention.sh" read "$home/off.json") || fail "fm-procevent-attention.sh read failed"
  assert_equals "items: 0" "$out" "fm-procevent-attention.sh read returned wrong output: $out"

  pass "legacy fm-attention.sh, fm-attention-lib.sh, and fm-procevent-attention.sh wrappers keep working"
}

test_legacy_registered_listener_keeps_working_and_migrates_state() {
  local home key aged_key list out show queue
  home=$(make_home legacy-listener)
  write_fake_page "$home"
  printf 'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\nauto-recheck-days=7\n' \
    > "$home/config/attention-ledger"
  fm_test_track_procevent_home "$home" "$home/procevent-claims"

  # Simulate a home upgraded mid-flight: old attention-testhome listener is still
  # bound and registered using bin/fm-procevent-attention.sh, and its published
  # item record still lives under legacy state/attention/items/.
  captain "$home" hold live-call --title "Live call" --reason "captain must pick" --repo sample \
    --option north --option south --recommend north >/dev/null || fail "hold live-call failed"
  FM_CAPTAIN_HOLD_NOW=2020-01-01T00:00:00Z captain "$home" hold old-call --title "Old call" \
    --reason "captain must decide" --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold old-call failed"
  key="fm:testhome:live-call:1:$STAMP"
  aged_key="fm:testhome:old-call:1:20200101000000"
  mkdir -p "$home/state/attention/items"
  mv "$home/state/quarterdeck/items/"*.rec "$home/state/attention/items/"
  rm -rf "$home/state/quarterdeck"

  captain "$home" bind attention-testhome >/dev/null || fail "could not bind legacy listener"
  cat > "$home/legacy-once.sh" <<SH
#!/usr/bin/env bash
if [ ! -e "$home/legacy-once.done" ]; then
  : > "$home/legacy-once.done"
  FM_ATTENTION_WAIT_SECONDS=2 FM_ATTENTION_POLL_SECONDS=1 exec "$ROOT/bin/fm-procevent-attention.sh" poll \\
    --home "$home" --state "$home/state" --config "$home/config"
fi
exit 3
SH
  chmod +x "$home/legacy-once.sh"
  run_procevent "$home" register attention attention-testhome -- "$home/legacy-once.sh" >/dev/null \
    || fail "could not register legacy listener"

  # 1. listen and sync keep the existing attention-testhome listener without
  # registering a duplicate quarterdeck-testhome, migrate legacy state/attention/items,
  # and auto-recheck uses the bound attention-testhome source id.
  quarterdeck "$home" listen || fail "listen failed with legacy listener registered"
  quarterdeck "$home" sync || fail "sync failed with legacy listener registered"
  list=$(run_procevent "$home" list)
  assert_contains "$list" "attention-testhome" "legacy listener disappeared after sync: $list"
  assert_not_contains "$list" "quarterdeck-testhome" "sync registered a duplicate quarterdeck listener beside legacy attention listener: $list"
  [ -f "$home/state/quarterdeck/items/live-call.1.$STAMP.rec" ] \
    || fail "legacy item record was not migrated to state/quarterdeck/items"
  [ ! -d "$home/state/attention/items" ] \
    || fail "legacy state/attention/items directory was left behind after migration"
  [ -f "$home/state/reconcile-requests/old-call.request" ] \
    || fail "auto-recheck failed to use the bound legacy attention-testhome listener"
  [ -n "$(page_item "$home" "$aged_key")" ] || fail "aged item disappeared during sync"

  # 2. An answer arriving on Quarterdeck is collected, fed, autohandled, and settled
  # by the still-registered attention-testhome listener.
  page_cli "$home" answer "$key" north
  out=$(run_listener_once "$home" attention-testhome)
  assert_contains "$out" "answers-fed: attention-testhome" "legacy listener did not feed answers: $out"
  assert_contains "$out" "autohandled: attention-testhome" "legacy listener did not autohandle capture: $out"
  show=$(tasks_in "$home" show live-call --full)
  assert_contains "$show" "state: done" "legacy listener answer did not close task: $show"
  assert_contains "$show" "Answer: north" "legacy listener answer lost choice: $show"
  assert_equals "closed" "$(item_status "$home" "$key")" "legacy listener did not settle item"
  assert_result_key "$home" "$key" "closed; your answer is recorded"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: procevent attention attention-testhome 1" \
    "legacy listener did not publish its wake: $queue"

  # 3. Removing config/attention-ledger retires attention-testhome cleanly; then
  # enabling config/quarterdeck registers the new quarterdeck-testhome listener.
  rm -f "$home/config/attention-ledger" "$home/legacy-once.done"
  out=$(run_listener_once "$home" attention-testhome)
  assert_contains "$out" "retired: attention-testhome" "legacy listener did not retire when flag was removed: $out"
  printf 'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\n' > "$home/config/quarterdeck"
  quarterdeck "$home" listen >/dev/null || fail "listen failed after legacy listener retired"
  list=$(run_procevent "$home" list)
  assert_contains "$list" "quarterdeck-testhome" "listen did not register quarterdeck-testhome after legacy retirement: $list"

  pass "a home whose legacy attention-<home-id> listener is still registered keeps working without duplication, migrates item state, and switches cleanly after retirement"
}

# An ordinary captain hold, its output in <home>/hold.out.
claim_hold() {  # <home> <task>
  captain "$1" hold "$2" --title "$2" --reason "captain must decide" --repo sample --needs decision --option yes --option no --recommend yes \
    > "$1/hold.out" 2>&1
}

poll_once() {  # <home>
  page_env "$1" env PATH="$1/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=1 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$1" --state "$1/state" --config "$1/config"
}

test_a_second_home_cannot_use_a_claimed_id() {
  local first second out key command
  local SHARED_LEDGER="$TMP_ROOT/claims/refused"
  first=$(page_home claim-first)
  second=$(page_home claim-second)
  claim_hold "$first" one || fail "the first home's hold failed: $(cat "$first/hold.out")"
  [ "$(cat "$SHARED_LEDGER.homes/testhome")" = "$(cd -P "$first" && pwd -P)" ] || fail "the first home did not claim its id"

  claim_hold "$second" two || fail "a refused publish failed the hold: $(cat "$second/hold.out")"
  grep -q 'two' "$second/data/backlog.md" || fail "a refused publish undid the hold"
  out=$(cat "$second/hold.out")
  assert_contains "$out" "$first" "the refusal does not name the owner: $out"
  assert_contains "$out" "QUARTERDECK_HOME" "the refusal does not offer a separate ledger: $out"
  assert_contains "$out" "home-id=" "the refusal does not offer another id: $out"
  for command in "publish two" sync listen "fyi note Title" "settle two 1"; do
    # shellcheck disable=SC2086 # Each entry is a command and its arguments.
    if out=$(printf 'Body.\n' | quarterdeck "$second" $command 2>&1); then
      fail "a home without the id ran $command"
    fi
    [ "$(grep -c 'belongs to another home' <<<"$out")" = 1 ] || fail "$command did not give exactly one refusal: $out"
  done
  [ ! -s "$second/page.log" ] || fail "a refused home reached the page: $(cat "$second/page.log")"
  assert_not_contains "$(run_procevent "$second" list)" "quarterdeck-testhome" "a refused home registered a listener"
  out=$(poll_once "$second" 2>/dev/null) || fail "a refused listener did not end cleanly"
  [ "$out" = '{"items":[],"off":true}' ] || fail "a refused listener does not retire: $out"

  claim_hold "$first" three || fail "the owner's next hold failed"
  quarterdeck "$first" sync || fail "the owner's sync failed after a refusal"
  for key in one three; do
    [ "$(item_status "$first" "fm:testhome:$key:1:$STAMP")" = open ] || fail "the owner's item $key is not on the page"
  done
  pass "a second home using a claimed id publishes nothing and listens to nothing, while the owner keeps working"
}

test_a_separate_ledger_or_id_is_allowed() {
  local first second mate
  first=$(page_home claim-ledger-a)
  second=$(page_home claim-ledger-b)
  claim_hold "$first" one || fail "the first home's hold failed"
  claim_hold "$second" two || fail "the second home's hold failed"
  [ "$(item_status "$second" "fm:testhome:two:1:$STAMP")" = open ] || fail "a home with its own ledger was refused"

  local SHARED_LEDGER="$TMP_ROOT/claims/mates"
  first=$(page_home claim-main 'port=1')
  claim_hold "$first" one || fail "the main home's hold failed"
  for mate in alpha beta; do
    second=$(page_home "claim-$mate" 'port=1')
    printf '%s\n' "$mate" > "$second/.fm-secondmate-home"
    claim_hold "$second" two || fail "$mate's hold failed"
    [ "$(item_status "$second" "fm:$mate:two:1:$STAMP")" = open ] || fail "second mate $mate was refused: $(cat "$second/hold.out")"
  done
  [ "$(item_status "$first" "fm:main:one:1:$STAMP")" = open ] || fail "the main home did not publish as main"
  pass "a separate ledger, and second mates with their own identities, are unaffected"
}

test_a_claim_is_taken_over_once_its_home_is_gone() {
  local first second
  local SHARED_LEDGER="$TMP_ROOT/claims/takeover"
  first=$(page_home claim-gone)
  second=$(page_home claim-heir)
  claim_hold "$first" one || fail "the first hold failed"
  ! quarterdeck "$second" sync 2>/dev/null || fail "the id was taken from a home that still exists"
  rm -rf -- "${first:?}"
  claim_hold "$second" two || fail "the heir's hold failed"
  [ "$(item_status "$second" "fm:testhome:two:1:$STAMP")" = open ] || fail "a deleted home still owns the id: $(cat "$second/hold.out")"
  pass "an id whose home was deleted can be claimed by another"
}

test_a_symlink_to_the_owner_is_the_same_home() {
  local home link out
  local SHARED_LEDGER="$TMP_ROOT/claims/symlink"
  home=$(page_home claim-real)
  link="$TMP_ROOT/claim-link"
  ln -s "$home" "$link"
  claim_hold "$home" one || fail "the hold failed"
  out=$(quarterdeck "$link" sync 2>&1) || fail "a symlink to the owner was refused: $out"
  # The ledger may be reached by another path as well.
  mkdir -p "$SHARED_LEDGER"
  ln -s "$TMP_ROOT/claims" "$TMP_ROOT/claims-link"
  out=$(page_home claim-other-path)
  ! SHARED_LEDGER="$TMP_ROOT/claims-link/symlink/" quarterdeck "$out" sync 2>/dev/null \
    || fail "another path to the same ledger hid the claim"
  pass "a home or ledger reached through a symlink is the same one"
}

test_only_one_of_many_simultaneous_claims_wins() {
  local i won=0 homes=() pids=()
  local ledger="$TMP_ROOT/claims/race"
  for i in 1 2 3 4 5 6; do
    mkdir -p "$TMP_ROOT/race-$i/state"
    homes+=("$TMP_ROOT/race-$i")
  done
  for i in "${homes[@]}"; do
    QUARTERDECK_HOME="$ledger" FM_HOME="$i" FM_STATE_OVERRIDE="$i/state" bash -c \
      '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-quarterdeck-lib.sh"; fm_quarterdeck_claim "$2" main' _ "$ROOT" "$i" 2>/dev/null &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do ! wait "$i" || won=$((won + 1)); done
  [ "$won" = 1 ] || fail "$won homes claimed one id at once"
  pass "homes that claim an id together get exactly one owner"
}

test_a_separate_ledger_isolates_every_page_command() {
  local home out
  home=$(page_home separate)
  cat > "$home/fakebin/attention-axi" <<SH
#!/usr/bin/env bash
printf '%s|%s\n' "\$QUARTERDECK_HOME" "\$ATTENTION_AXI_HOME" >> "$home/ledgers.log"
SH
  rm -f "$home/fakebin/systemctl"
  cat > "$home/fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/systemctl.log"
echo active
SH
  chmod +x "$home/fakebin/attention-axi" "$home/fakebin/systemctl"
  printf 'home-id=testhome\ncli=attention-axi\n' > "$home/config/quarterdeck"
  ( cd "$home" && printf 'Body.\n' | SHARED_LEDGER=relative-ledger quarterdeck "$home" fyi note Title ) \
    || fail "fyi on a separate ledger failed"
  [ "$(sort -u "$home/ledgers.log")" = "$home/relative-ledger|$home/relative-ledger" ] \
    || fail "the legacy page command was not given the separate ledger: $(cat "$home/ledgers.log")"

  if out=$(QUARTERDECK_WEB_PORT=4380 quarterdeck "$home" serve 2>&1); then
    fail "a separate ledger used the shared page server: $out"
  fi
  assert_contains "$out" "port=" "the refusal does not say how to serve a separate ledger: $out"
  [ ! -e "$home/systemctl.log" ] || fail "a separate ledger touched the shared user services: $(cat "$home/systemctl.log")"
  pass "a separate ledger reaches the legacy page command and never uses the shared server"
}

test_needs_answer_button_converts_notice_once() {
  local home caps="wait response result-text" key=fm-news:testhome:two-ways plain_key=fm-news:testhome:plain-text
  local stub misses holds held_key
  home=$(page_home needs-answer)
  : > "$home/config/fleet-ledger"
  printf 'Two ways forward, I recommend the first.\n' \
    | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi --author dispatcher two-ways "Two ways forward" \
    || fail "could not post fyi notice"
  printf 'Just a status note.\n' \
    | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi plain-text "Plain note" \
    || fail "could not post plain notice"

  # Stub engine: first call tries to answer as fyi (must be refused), second call
  # returns a real question with options.
  stub="$home/fakebin/claude"
  cat > "$stub" <<SH
#!/usr/bin/env bash
count_file="$home/engine-calls"
n=\$(cat "\$count_file" 2>/dev/null || echo 0)
n=\$((n + 1))
printf '%s\n' "\$n" > "\$count_file"
if [ "\$n" -eq 1 ]; then
  text='DECISION {"verdict":"captain","summary":"still fyi","captain":"Just letting you know.","kind":"fyi","started":[],"follow_ups":[]}'
else
  text='DECISION {"verdict":"captain","summary":"pick a way forward","captain":"There are two ways forward; I recommend the first.","kind":"question","asks":{"question":"Which way forward?","options":[{"choice":"First way","consequence":"ships sooner"},{"choice":"Second way","consequence":"keeps old behavior"}],"recommend":"First way","task":""},"started":[],"follow_ups":[]}'
fi
jq -cn --arg t "\$text" '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:\$t}'
SH
  chmod +x "$stub"

  # Plain text "This needs my answer" without structured action must NOT trigger notice.missed.
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$plain_key" "This needs my answer"
  # Structured action="needs-answer" triggers conversion.
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer

  arm_listener "$home"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null

  assert_equals 2 "$(cat "$home/engine-calls")" "no-fyi conversion did not refuse fyi on try 1 and succeed on try 2"
  misses=$(grep -F '"event":"notice.missed"' "$home/state/fleet-ledger.jsonl" || true)
  assert_equals 1 "$(printf '%s\n' "$misses" | grep -c .)" "expected exactly one notice.missed event: $misses"
  assert_equals "fm-news:testhome:two-ways|Two ways forward|dispatcher" \
    "$(jq -r '[.key, .title, .author] | join("|")' <<<"$misses")" \
    "notice.missed fields wrong: $misses"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] \
    || fail "old notice was not resolved after conversion"
  holds=$(grep -c 'Captain hold options:' "$home/data/backlog.md" || true)
  assert_equals 1 "$holds" "expected exactly one held question in backlog"
  held_key=$(jq -r '[.[] | select(.status == "open" and (.key | startswith("fm:testhome:")))] | .[0].key // ""' "$home/page.json")
  [ -n "$held_key" ] || fail "converted question was not published to Quarterdeck"
  assert_equals 1 "$(open_items "$home")" "expected only the new question open on Quarterdeck"

  # Repeated delivery of the same needs-answer event must NOT create a second miss or question.
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer
  rm -f -- "$home/once.done"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc '"event":"notice.missed"' "$home/state/fleet-ledger.jsonl")" \
    "repeated delivery logged a second notice.missed"
  assert_equals 1 "$(grep -c 'Captain hold options:' "$home/data/backlog.md")" \
    "repeated delivery created a second held question"
  assert_equals 2 "$(cat "$home/engine-calls")" \
    "repeated delivery ran the decision engine again"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] \
    || fail "repeated delivery left old notice open"
  pass "needs-answer button converts notice once with one miss and ignores plain text without action"
}

test_needs_answer_conversion_is_not_run_by_the_dispatcher() {
  local home caps="wait response result-text" key=fm-news:testhome:busy stub holder
  home=$(page_home needs-answer-busy)
  : > "$home/config/dispatcher"
  printf 'Pick one.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi --author dispatcher busy "Busy slots" \
    || fail "could not post fyi notice"
  stub="$home/fakebin/claude"
  cat > "$stub" <<SH
#!/usr/bin/env bash
echo call >> "$home/engine-calls"
jq -cn --arg t 'DECISION {"verdict":"captain","summary":"pick","captain":"Pick one.","kind":"question","asks":{"question":"Which?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":""},"started":[],"follow_ups":[]}' '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:\$t}'
SH
  chmod +x "$stub"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer
  arm_listener "$home"

  FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; mkdir -p "$2" && chmod 700 "$2" && fm_lock_try_acquire "$2/slot-1" && : > "$3" && exec sleep 60' \
    _ "$ROOT" "$home/slots" "$home/locked" &
  holder=$!
  until [ -e "$home/locked" ]; do kill -0 "$holder" 2>/dev/null || fail "could not take the slot"; sleep 0.1; done
  FM_DISPATCHER_SLOTS=1 FM_DISPATCHER_SLOT_DIR="$home/slots" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  kill "$holder"; wait "$holder" 2>/dev/null || true
  [ -d "$home/state/dispatch/events" ] || fail "no conversion event was left to retry"
  [ ! -e "$home/engine-calls" ] || fail "a conversation ran with every slot taken"

  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DISPATCHER_SLOT_DIR="$home/slots" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" \
    FM_TEST_HARNESS=claude page_env "$home" bash "$ROOT/bin/fm-dispatcher.sh" once >/dev/null 2>&1 || true
  [ ! -e "$home/engine-calls" ] || fail "the dispatcher ran the listener's conversion event"
  pass "a waiting needs-answer conversion is left to the listener"
}

# A home whose notice <id> the captain marked needs-answer, with an engine that
# prints <engine-text>.
marked_notice_home() {  # <name> <id> <engine-text>
  local home
  home=$(page_home "$1")
  printf 'Pick one.\n' | quarterdeck "$home" fyi --author dispatcher "$2" "Pick one" || return 1
  printf '%s\n' "$3" > "$home/engine-text"
  cat > "$home/fakebin/claude" <<SH
#!/usr/bin/env bash
echo call >> "$home/engine-calls"
jq -Rcn '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:input}' "$home/engine-text"
SH
  chmod +x "$home/fakebin/claude"
  page_cli "$home" answer "fm-news:testhome:$2" "This needs my answer" --action needs-answer || return 1
  arm_listener "$home" >/dev/null || return 1
  printf '%s\n' "$home"
}

listen_again() {  # <home>
  rm -f -- "$1/once.done"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$1/fakebin/claude" run_listener_once "$1" quarterdeck-testhome >/dev/null 2>&1
}

live_instructions() { cat "$1"/state/dispatch/live.inbox/*.msg 2>/dev/null; }

ASKING_DECISION='DECISION {"verdict":"captain","summary":"pick","captain":"Pick one.","kind":"question","asks":{"question":"Which?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":""},"started":[],"follow_ups":[]}'

test_a_handed_over_notice_closes_only_once_its_question_is_on_the_page() {
  local home key=fm-news:testhome:handed question=ask-needs-answer-handed item
  export FAKE_QUARTERDECK_CAPS="wait response result-text resolve-reason"
  home=$(marked_notice_home needs-answer-handed handed 'I could not decide.') || fail "could not set up the marked notice"
  listen_again "$home"
  assert_equals 2 "$(grep -c . "$home/engine-calls")" "the decision was not given its two tries"
  assert_contains "$(live_instructions "$home")" "hold it as captain question $question" "the hand-over does not name the question"
  assert_equals 1 "$(find "$home/state/dispatch/live.inbox" -maxdepth 1 -name '*.msg' | grep -c .)" "the hand-over was told twice"
  item=$(page_item "$home" "$key")
  assert_equals "answered|" "$(jq -r '[.status, .closeReason // ""] | join("|")' <<<"$item")" "the notice closed before its question was asked"

  # Never asked: the notice stays open and the live firstmate is reminded.
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_contains "$(live_instructions "$home")" "nobody has asked its question yet" "an unasked question was not brought up again"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "an unasked notice closed on a later pass"

  captain "$home" hold "$question" --title "Pick one" --reason "Which?" --needs decision \
    --option "A => ships A" --option "B => ships B" --recommend A >/dev/null || fail "the live firstmate could not ask"
  listen_again "$home"
  item=$(page_item "$home" "$key")
  assert_equals "closed|converted to a held question" "$(jq -r '[.status, .closeReason // ""] | join("|")' <<<"$item")" \
    "the notice did not close once its question was on the page: $item"
  assert_equals 1 "$(open_items "$home")" "the question is not the one open card"
  assert_equals 2 "$(grep -c . "$home/engine-calls")" "the decision ran again"
  unset FAKE_QUARTERDECK_CAPS
  pass "a notice handed to the live firstmate closes only once its question is on the page"
}

test_a_notice_whose_question_could_not_be_asked_stays_open() {
  local home key
  export FAKE_QUARTERDECK_CAPS="wait response result-text resolve-reason"

  # The backlog refuses the question.
  key=fm-news:testhome:unheld
  home=$(marked_notice_home needs-answer-unheld unheld "$ASKING_DECISION") || fail "could not set up the marked notice"
  mv "$home/data/backlog.md" "$home/data/backlog.kept"
  mkdir "$home/data/backlog.md"
  listen_again "$home"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice closed though its question was not held"
  assert_contains "$(live_instructions "$home")" "Notice $key needs an answer and is still open: its question could not be held" \
    "the live firstmate was not told the question was not held"
  rmdir "$home/data/backlog.md"
  mv "$home/data/backlog.kept" "$home/data/backlog.md"
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_equals closed "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice did not close once its question was held"
  assert_equals 1 "$(open_items "$home")" "the retried question is not on the page"

  # The question is held, but the page refuses its card.
  key=fm-news:testhome:unshown
  home=$(marked_notice_home needs-answer-unshown unshown "$ASKING_DECISION") || fail "could not set up the marked notice"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/fakebin/page-real"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
[ "\$1" != add ] || exit 1
exec "$home/fakebin/page-real" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  listen_again "$home"
  captain "$home" open ask-needs-answer-unshown || fail "the question is not held"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice closed though its question is not on the page"
  assert_contains "$(live_instructions "$home")" "the page did not take it" "the live firstmate was not told the page refused the question"
  mv "$home/fakebin/page-real" "$home/fakebin/firstmate-quarterdeck"
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_equals closed "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice did not close once its question was shown"
  assert_equals 1 "$(open_items "$home")" "the held question is not on the page"
  assert_equals 1 "$(grep -c . "$home/engine-calls")" "the decision ran again"
  unset FAKE_QUARTERDECK_CAPS
  pass "a notice whose question could not be asked stays open and the live firstmate is told"
}

test_retire_passes_reason_and_by_when_supported_and_falls_back_otherwise() {
  local home decision ev item key pr_url
  home=$(page_home retire-reason)
  decision="$home/decision.txt"
  ev="$home/evidence.txt"
  printf 'Go with option A.\n' > "$decision"
  printf 'Condition cleared upstream; no choice left.\n' > "$ev"

  # 1. Without resolve-reason capability: falls back to plain `resolve <key>`.
  FAKE_QUARTERDECK_CAPS="" captain "$home" hold legacy-retire --title "Legacy retire" \
    --reason "pick A or B" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold legacy-retire failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="" captain "$home" answer legacy-retire --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer without resolve-reason capability failed"
  item=$(page_item "$home" "fm:testhome:legacy-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "legacy retire did not close item"
  assert_equals "session" "$(jq -r '.closedBy' <<<"$item")" "legacy retire passed --by unexpectedly"
  assert_not_contains "$(cat "$home/page.log")" "--reason" "legacy resolve was passed --reason"
  assert_not_contains "$(cat "$home/page.log")" "--by" "legacy resolve was passed --by"

  # 2. With resolve-reason capability: captain answer passes --by captain and --reason with source.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold chat-retire --title "Chat retire" \
    --reason "pick A or B" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold chat-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer chat-retire --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer with resolve-reason failed"
  item=$(page_item "$home" "fm:testhome:chat-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "chat-retire did not close item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "captain answer did not pass --by captain"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "captain chat" "captain answer did not pass source in --reason: $item"

  # 3. Supervisor-initiated reconcile close passes supervisor name and evidence, never captain.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold sup-retire --title "Sup retire" \
    --reason "still needed?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sup-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close sup-retire --evidence-file "$ev" --by dispatcher >/dev/null \
    || fail "supervisor reconcile close failed"
  item=$(page_item "$home" "fm:testhome:sup-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sup-retire did not close item"
  assert_equals "dispatcher" "$(jq -r '.closedBy' <<<"$item")" "reconcile close did not pass --by dispatcher"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "reconcile close did not pass evidence in --reason: $item"

  # 4. PR settlement passes the PR event cause and --by pr-settlement.
  : > "$home/config/hold-pr-settle"
  pr_url="https://github.com/example/repo/pull/42"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold pr-retire --title "PR retire" \
    --reason "wait for PR 42?" --repo sample --needs decision --option Merge --option Drop --recommend Merge >/dev/null \
    || fail "hold pr-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" pr-policy pr-retire "$pr_url" merged close >/dev/null \
    || fail "pr-policy failed"
  mkdir -p "$home/data/pr-retire"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1",
    task: "pr-retire",
    records: [{
      kind: "pr",
      url: $url,
      checked_at: "2026-01-02T04:00:00Z",
      error: null,
      retired: null,
      verdict: null,
      seen: [],
      pending: [],
      notified: [],
      observation: {
        state: "merged",
        head: "0123456789abcdef0123456789abcdef01234567",
        draft: false,
        mergeable: "mergeable",
        can_merge: true,
        review_decision: "APPROVED",
        checks: [],
        reviews: [],
        events: []
      }
    }]
  }' > "$home/data/pr-retire/contributions.json"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" settle-pr pr-retire "$pr_url" >/dev/null \
    || fail "settle-pr failed"
  item=$(page_item "$home" "fm:testhome:pr-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "pr-retire did not close item"
  assert_equals "pr-settlement" "$(jq -r '.closedBy' <<<"$item")" "PR settlement did not pass --by pr-settlement"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "PR merged: $pr_url (close)" \
    "PR settlement did not pass PR cause in --reason: $item"

  # 5. `fm-captain-hold.sh supersede` passes the replacement id as --reason and supervisor as --by.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold old-q --title "Old question" \
    --reason "old choice?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold old-q failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold new-q --title "New question" \
    --reason "replacement choice?" --repo sample --needs decision --option C --option D --recommend C >/dev/null \
    || fail "hold new-q failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" supersede old-q --by new-q >/dev/null \
    || fail "supersede old-q failed"
  item=$(page_item "$home" "fm:testhome:old-q:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "supersede did not close old-q card"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "supersede did not pass supervisor in --by"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "superseded by new-q" \
    "supersede did not pass replacement id in --reason: $item"
  item=$(tasks_in "$home" show old-q --full)
  assert_contains "$item" "Reconciled by: firstmate" "supersede left no recorded actor"
  assert_contains "$item" "Replaced by the captain question on task new-q." "supersede left no recorded evidence"

  # 6. Sync retires two missed settles on different occurrences using each
  # occurrence's own resolution block, and probes resolve --help once.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold super-call --title "Super call" \
    --reason "old question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold super-call failed"
  cp "$home/state/quarterdeck/items/super-call.1.$STAMP.rec" "$home/saved-super-first.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer super-call --decision-file "$decision" --source "first chat" --release >/dev/null \
    || fail "first answer on super-call failed"
  FM_CAPTAIN_HOLD_NOW=2026-01-03T03:04:05Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold super-call --new-question --reason "new question?" --needs decision --option C --option D --recommend C >/dev/null \
    || fail "re-hold super-call failed"
  local first_key second_key
  first_key="fm:testhome:super-call:1:$STAMP"
  second_key="fm:testhome:super-call:2:20260103030405"
  cp "$home/state/quarterdeck/items/super-call.2.20260103030405.rec" "$home/saved-super-second.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close super-call --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "second reconcile on super-call failed"
  jq -c --arg a "$first_key" --arg b "$second_key" \
    'map(if .key == $a or .key == $b then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-super-first.rec" "$home/state/quarterdeck/items/super-call.1.$STAMP.rec"
  cp "$home/saved-super-second.rec" "$home/state/quarterdeck/items/super-call.2.20260103030405.rec"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync for two missed settles failed"
  item=$(page_item "$home" "$first_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire $first_key"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "sync used the wrong occurrence block for $first_key: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "first chat" \
    "sync did not preserve occurrence 1's source for $first_key: $item"
  item=$(page_item "$home" "$second_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire $second_key"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync used the wrong occurrence block for $second_key: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync did not preserve occurrence 2's evidence for $second_key: $item"
  assert_equals "1" "$(grep -c '^resolve --help$' "$home/page.log")" \
    "sync probed resolve --help more than once: $(cat "$home/page.log")"

  # 7. Sync fallback after a missed settle reads the recorded resolution block.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold sync-rec --title "Sync rec" \
    --reason "still open?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sync-rec failed"
  # Close via reconcile while temporarily keeping the .rec file so sync must retire it.
  cp "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec" "$home/saved-sync-rec.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close sync-rec --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "reconcile sync-rec failed"
  # Simulate missed settle: restore open status in page store and .rec file, then run sync.
  jq -c --arg k "fm:testhome:sync-rec:1:$STAMP" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-sync-rec.rec" "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync fallback failed"
  item=$(page_item "$home" "fm:testhome:sync-rec:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync fallback did not close card"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync fallback did not preserve Reconciled by"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync fallback did not preserve reconciliation evidence: $item"
  [ ! -e "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec" ] \
    || fail "sync fallback did not remove local item record after retiring sync-rec"

  # 8. Strict resolve gate: unanswered question or action refuses missing --reason
  # or --by, while notices and answered items still close without them, and sync
  # retires an unanswered action card closed by a recorded cause cleanly.
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" hold act-retire --title "Act retire" \
    --reason "confirm deploy?" --repo sample --needs action >/dev/null \
    || fail "hold act-retire failed"
  local act_key="fm:testhome:act-retire:1:$STAMP"
  local strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --reason/--by"
  strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" --reason "only reason" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --by"
  strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" --by "firstmate" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --reason"
  # Notices and answered items still close without --reason/--by under resolve-reason.
  printf 'FYI body.\n' | FAKE_QUARTERDECK_CAPS="action resolve-reason" quarterdeck "$home" fyi strict-fyi "Strict FYI" \
    || fail "fyi strict-fyi failed"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "fm-news:testhome:strict-fyi" \
    || fail "strict fake refused bare resolve on a notice"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" hold ans-retire --title "Ans retire" \
    --reason "pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold ans-retire failed"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" answer "fm:testhome:ans-retire:1:$STAMP" "A"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "fm:testhome:ans-retire:1:$STAMP" \
    || fail "strict fake refused bare resolve on an answered question"
  # Unanswered action card whose call was closed by a recorded cause is retired by sync.
  cp "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec" "$home/saved-act-retire.rec"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" reconcile close act-retire --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "reconcile act-retire failed"
  jq -c --arg k "$act_key" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-act-retire.rec" "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" quarterdeck "$home" sync || fail "sync against strict fake failed for act-retire"
  item=$(page_item "$home" "$act_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not close unanswered action card against strict fake: $item"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync did not store --by on unanswered action card: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync did not store --reason on unanswered action card: $item"
  [ ! -e "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec" ] \
    || fail "sync did not remove local item record for act-retire"

  pass "retire passes --reason and --by for answer, reconcile, PR settlement, supersede, and sync fallback, and falls back when unsupported"
}

test_only_a_resolution_for_this_question_closes_its_card() {
  local home decision first second third before out verb item
  home=$(page_home own-resolution)
  decision="$home/decision.txt"
  printf 'Go.\n' > "$decision"
  captain "$home" hold reask --title "Reask" --reason "first question?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  first=fm:testhome:reask:1:$STAMP
  before=$(cat "$home/data/backlog.md")
  for verb in "answer --release" answer park; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand and flag.
    out=$(captain "$home" ${verb%% *} reask --decision-file "$decision" ${verb#"${verb%% *}"} 2>&1) \
      && fail "$verb without --source settled an open captain call: $out"
    assert_contains "$out" "--source" "$verb refusal did not ask for --source: $out"
    assert_equals "$before" "$(cat "$home/data/backlog.md")" "refused $verb changed the backlog"
    [ "$(item_status "$home" "$first")" = open ] || fail "refused $verb closed the card"
  done
  captain "$home" answer reask --decision-file "$decision" --source "captain chat" --release >/dev/null \
    || fail "release answer failed"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z captain "$home" hold reask --new-question --reason "second question?" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "second hold failed"
  second=fm:testhome:reask:2:20260203040506
  [ "$(item_status "$home" "$second")" = open ] || fail "the second question was not published: $(cat "$home/page.json")"
  (cd "$home" && tasks-axi unhold reask) >/dev/null || fail "could not unhold"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$second")" = open ] \
    || fail "the answer to the first question closed the second card: $(cat "$home/page.json")"
  assert_equals 1 "$(grep -c 'card-unrecorded reask' "$home/state/.wake-queue")" \
    "sync did not report the uncovered second card"
  assert_contains "$(cat "$home/state/.wake-queue")" "first hold it again with bin/fm-captain-hold.sh hold reask" \
    "card-unrecorded notice did not put re-holding first for an unheld task"
  assert_contains "$(cat "$home/state/.wake-queue")" "--needs action" \
    "card-unrecorded notice did not include --needs action in the re-hold command"
  assert_contains "$(cat "$home/state/.wake-queue")" "--new-question" \
    "card-unrecorded notice did not note --new-question in the re-hold command"
  # Re-holding reask records a reconcile and closes the kept occurrence-2 card.
  FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold reask --new-question --reason "third question?" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "third hold failed"
  third=fm:testhome:reask:3:20260204050607
  assert_equals "open" "$(item_status "$home" "$third")" "the replacement card was not published"
  item=$(page_item "$home" "$second")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "re-holding did not supersede the kept occurrence-2 card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "superseded occurrence-2 card did not record supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: third question?" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "replaced occurrence-2 card did not record what replaced it: $item"
  pass "a card closes only on a resolution recorded for its own question, and settling needs --source"
}

test_suite_wrote_nothing_outside_temp_quarterdeck_home() {
  local err qd_files
  if ! err=$(check_no_writes_outside_quarterdeck_home "$QUARTERDECK_HOME" "$GUARD_LOG" \
    "$ATTENTION_AXI_HOME" "$XDG_DATA_HOME" "$HOME" 2>&1); then
    fail "$err"
  fi
  if [ -e "$QUARTERDECK_HOME" ]; then
    qd_files=$(find "$QUARTERDECK_HOME" -mindepth 1 -print 2>/dev/null)
    [ -z "$qd_files" ] || fail "fake-page tests unexpectedly wrote into QUARTERDECK_HOME: $qd_files"
  fi
  pass "the quarterdeck suite wrote nothing outside the temp QUARTERDECK_HOME and never reached a real CLI or server"
}

test_an_unapplied_answer_refuses_a_replacement() {
  local home key decision before out show
  home=$(page_home unapplied)
  key=fm:testhome:pending:1:$STAMP
  captain "$home" hold pending --title "Pending" --reason "Pick A or B?" --repo sample \
    --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  page_cli "$home" answer "$key" "A"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold pending --reason "Pick X or Y?" 2>&1) \
    && fail "an in-place replacement dropped an unapplied answer: $out"
  assert_contains "$out" "waiting to be applied" "the refusal did not name the waiting answer: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused replacement changed the backlog"
  assert_equals "answered" "$(item_status "$home" "$key")" "the refused replacement touched the card"

  (cd "$home" && tasks-axi unhold pending) >/dev/null || fail "could not unhold"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold pending --reason "Pick X or Y?" --needs action 2>&1) \
    && fail "a re-hold dropped an unapplied answer: $out"
  assert_contains "$out" "waiting to be applied" "the re-hold refusal did not name the waiting answer: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused re-hold changed the backlog"

  (cd "$home" && tasks-axi hold pending --reason "Pick A or B?" --kind captain) >/dev/null || fail "could not restore the hold"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show pending --full)
  assert_contains "$show" "state: done" "the listener did not apply the kept answer: $show"
  assert_equals "closed" "$(item_status "$home" "$key")" "the applied answer left its card open"

  key=fm:testhome:unread:1:$STAMP
  captain "$home" hold unread --title "Unread" --reason "Pick A or B?" --repo sample \
    --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/firstmate-quarterdeck"
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold unread --reason "Pick X or Y?" 2>&1) \
    && fail "a replacement went ahead with an unreadable card: $out"
  assert_contains "$out" "could not be read" "the refusal did not say the status was unreadable: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused replacement changed the backlog"
  mv "$home/real-page" "$home/fakebin/firstmate-quarterdeck"

  cat > "$home/late-answer" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = resolve ] || [ "\${1:-}" = show ]; then
  if [ -e "$home/checked" ]; then
    "$home/real-page" answer "$key" "B"
    rm -f "$home/checked"
  elif [ "\$1" = show ] && [ ! -e "$home/answered-late" ]; then
    : > "$home/checked"; : > "$home/answered-late"
  fi
fi
exec "$home/real-page" "\$@"
SH
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  mv "$home/late-answer" "$home/fakebin/firstmate-quarterdeck"
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  captain "$home" hold unread --reason "Pick X or Y?" >/dev/null || fail "replacement failed"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "answered" "$(item_status "$home" "$key")" "a late answer was closed by the replacement"
  [ -e "$home/state/quarterdeck/items/unread.1.$STAMP.rec" ] || fail "a late answer lost its record"
  assert_equals "false" "$(jq -r '.acknowledged' <<<"$(page_item "$home" "$key")")" "a late answer was acknowledged"
  pass "a question is not replaced over an answer the captain already gave"
}

test_a_failed_settle_never_reuses_a_replaced_card() {
  local home first second item
  home=$(page_home failed-settle)
  first=fm:testhome:swap:1:$STAMP
  second=fm:testhome:swap:2:$STAMP
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold swap --title "Swap" --reason "Pick A or B?" \
    --repo sample --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != resolve ] || [ "\${2:-}" = --help ] || exit 1
exec "$home/real-page" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold swap --reason "Pick X or Y?" >/dev/null 2>&1 \
    || fail "replacement hold failed"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$first")")" "Pick A or B?" \
    "the new question was published on the old key"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$second")")" "Pick X or Y?" \
    "the new question did not get the next key"
  mv "$home/real-page" "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire the replaced card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "the replaced card lost its closer: $item"
  assert_equals "open" "$(item_status "$home" "$second")" "sync closed the new card"
  pass "a card recorded as replaced is never reused and sync retires it with its cause"
}

test_settle_never_credits_an_older_card_to_the_captain() {
  local home first item
  home=$(page_home older-cause)
  first=fm:testhome:older:1:$STAMP
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold older --title "Older" --reason "Pick A or B?" \
    --repo sample --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  cp "$home/state/quarterdeck/items/older.1.$STAMP.rec" "$home/saved.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold older --reason "Pick X or Y?" >/dev/null \
    || fail "replacement hold failed"
  jq -c --arg k "$first" 'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved.rec" "$home/state/quarterdeck/items/older.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" settle older 2 --reason "captain answered" --by captain \
    || fail "settle failed"
  item=$(page_item "$home" "$first")
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "an older card was credited to the captain: $item"
  assert_contains "$(jq -r '.closeReason' <<<"$item")" "Replaced question" "the older card lost its own cause: $item"
  pass "settle closes an older card only under its own recorded cause"
}

test_flag_absent_touches_nothing
test_hold_publishes_an_item_with_context
test_documents_reach_the_page_and_stay
test_questions_from_one_origin_share_a_topic
test_unrelated_mark_follows_its_question
test_page_without_topics_still_gets_every_question
test_picture_paths_and_missing_documents_are_refused
test_same_named_pictures_get_distinct_names
test_news_must_say_it_asks_nothing
test_large_backlog_still_publishes
test_sparse_call_says_no_more_context
test_action_kind_and_capabilities
test_answer_settles_and_new_question_guard
test_shape_is_kept_on_repeat_and_dropped_on_new_lifecycle
test_sync_resolves_closed_calls_and_snoozes_dated_ones
test_park_records_and_replays
test_listener_applies_page_answers
test_listener_applies_now_next_and_drop
test_listener_closes_already_done_as_done
test_an_answer_this_home_does_not_know_stays_held_and_says_so
test_already_done_on_a_notice_asks_for_nothing
test_page_button_text_is_never_a_captain_note
test_a_priority_that_could_not_be_set_is_reported
test_a_refused_release_keeps_the_previous_priority
test_drop_is_refused_for_dependents_and_live_work
test_a_refused_drop_writes_its_result_through_the_page_command
test_listener_keeps_a_release_refused_while_away
test_listener_applies_a_later_snooze
test_cleanup_raises_sibling_notices
test_serve_adopts_an_active_service
test_a_new_hold_lifecycle_gets_a_new_item
test_sync_rebuilds_a_lost_page_and_registers_the_listener
test_start_syncs_although_the_server_cannot_start
test_a_removed_date_clears_the_page_snooze
test_later_keeps_the_hold_and_reports_a_refusal_once
test_an_old_answer_never_reaches_a_newer_question
test_reconcile_note_replaces_the_recheck_result
test_auto_recheck_retries_a_request_that_was_not_filed
test_removing_the_flag_retires_the_listener
test_an_interrupted_park_is_finished_not_asked_again
test_an_interrupted_answer_close_is_finished
test_a_failed_later_keeps_the_captains_date
test_a_failed_later_never_outlives_a_new_date
test_response_ids_reach_ack_and_result_when_offered
test_result_passes_the_line_as_text_when_the_page_command_requires_it
test_wait_events_shape_handles_answer_snooze_and_recheck
test_what_the_captain_does_on_a_notice_reaches_firstmate
test_a_notice_reply_is_kept_until_it_is_handed_over
test_answers_to_a_closed_home_are_applied_without_its_session
test_a_started_listener_serves_a_closed_home
test_a_closed_home_whose_main_home_cannot_be_told_falls_back
test_a_closed_homes_notice_reply_is_handed_over_once
test_a_question_a_turn_ends_on_is_one_item
test_a_declared_question_answered_on_the_page_reaches_the_session
test_a_relayed_secondmate_question_stays_one_item
test_wait_event_fields_take_precedence_and_bare_array_still_works
test_list_read_recheck_and_later_use_per_response_ids
test_raised_at_is_passed_when_supported_and_omitted_when_unsupported_or_unknown
test_new_hold_requires_declaration_when_quarterdeck_flag_present
test_pause_uses_parked_hold_and_never_publishes
test_undeclared_older_captain_holds_stay_published_while_parked_never_do
test_legacy_config_only_publishes_guards_syncs_and_precedence
test_legacy_command_and_library_wrappers
test_legacy_registered_listener_keeps_working_and_migrates_state
test_now_and_next_update_explicit_queue_order
test_isolation_blocks_real_ledger_and_detects_outside_writes
test_a_second_home_cannot_use_a_claimed_id
test_a_separate_ledger_or_id_is_allowed
test_a_claim_is_taken_over_once_its_home_is_gone
test_a_symlink_to_the_owner_is_the_same_home
test_only_one_of_many_simultaneous_claims_wins
test_a_separate_ledger_isolates_every_page_command
test_needs_answer_button_converts_notice_once
test_needs_answer_conversion_is_not_run_by_the_dispatcher
test_a_handed_over_notice_closes_only_once_its_question_is_on_the_page
test_a_notice_whose_question_could_not_be_asked_stays_open
test_failed_rehold_leaves_kept_card_open_with_no_record() {
  local home first second wrapbin out show item
  home=$(page_home failed-rehold)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold fail-rehold --title "Fail rehold" \
    --reason "original question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "initial hold failed"
  first="fm:testhome:fail-rehold:1:$STAMP"
  (cd "$home" && tasks-axi unhold fail-rehold) >/dev/null || fail "bare unhold failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  assert_equals "open" "$(item_status "$home" "$first")" "sync did not keep card after bare unhold"

  # Fail `tasks-axi hold` during the re-hold; no reconcile record may be left behind.
  wrapbin="$home/failhold-bin"
  mkdir -p "$wrapbin"
  cat > "$wrapbin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = hold ] && [ "\${2:-}" = fail-rehold ]; then
  echo "simulated hold failure" >&2
  exit 1
fi
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$wrapbin/tasks-axi"
  if out=$(PATH="$wrapbin:$PATH" FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold fail-rehold --reason "replacement question?" --needs action 2>&1); then
    fail "re-hold succeeded despite simulated tasks-axi hold failure: $out"
  fi
  show=$(tasks_in "$home" show fail-rehold --full)
  assert_not_contains "$show" "Resolution recorded by" \
    "failed re-hold left a reconcile record behind: $show"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after failed re-hold failed"
  assert_equals "open" "$(item_status "$home" "$first")" \
    "sync closed the kept card after a failed re-hold: $(cat "$home/page.json")"

  # Retrying without --new-question succeeds because no resolution was recorded on the failed hold.
  FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold fail-rehold --reason "replacement question?" --needs action >/dev/null \
    || fail "retry after failed re-hold was refused"
  second="fm:testhome:fail-rehold:2:20260204050607"
  assert_equals "open" "$(item_status "$home" "$second")" "retry did not publish replacement card"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "retry did not close kept card"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "retry did not record supervisor on closed card"
  pass "a failed re-hold writes no reconcile record, leaves the kept card open across sync, and allows retry without --new-question"
}

test_repeated_hold_question_change_records_replacement_and_identical_is_noop() {
  local home first second wrapbin out show item
  home=$(page_home repeat-replace)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --title "In place" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "initial hold failed"
  first="fm:testhome:in-place:1:$STAMP"

  # 1. Identical question adds no resolution record and keeps the same card.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --reason "Pick A or B?" --until 2099-01-01 >/dev/null \
    || fail "identical repeat hold failed"
  show=$(tasks_in "$home" show in-place --full)
  assert_not_contains "$show" "Resolution recorded by" "identical repeat hold wrote a resolution record: $show"
  assert_equals "open" "$(item_status "$home" "$first")" "identical repeat hold closed the card"

  # 2. Failed record write rolls back the hold and leaves the old question and card unchanged.
  wrapbin="$home/failrec-bin"
  mkdir -p "$wrapbin"
  cat > "$wrapbin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = update ] && [ "\${2:-}" = in-place ]; then
  for a in "\$@"; do
    if [ "\$a" = "--archive-body" ]; then
      echo "simulated record write failure" >&2
      exit 1
    fi
  done
fi
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$wrapbin/tasks-axi"
  if out=$(PATH="$wrapbin:$PATH" FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold in-place --reason "Pick X or Y?" 2>&1); then
    fail "repeat hold succeeded despite failed replacement record write: $out"
  fi
  assert_contains "$out" "old question kept unchanged" "failed record write did not report keeping the old question: $out"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show in-place --full)
  assert_contains "$show" 'hold_reason: "Pick A or B?"' "failed record write overwrote the old question: $show"
  assert_not_contains "$show" "Resolution recorded by" "failed record write left a resolution record: $show"
  assert_equals "open" "$(item_status "$home" "$first")" "failed record write closed the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$first")")" "Pick A or B?" \
    "failed record write altered the published card"

  # 3. Changing the question records a reconcile, closes the old card, opens the new card,
  # and rejects any answer typed on the old card.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --reason "Pick X or Y?" >/dev/null \
    || fail "changed repeat hold failed"
  second="fm:testhome:in-place:2:$STAMP"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "changed repeat hold did not close the old card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "changed repeat hold did not record supervisor: $item"
  assert_equals "reconciled: Replaced question (Pick A or B?) with: Pick X or Y?" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "changed repeat hold recorded wrong close reason: $item"
  assert_equals "open" "$(item_status "$home" "$second")" "changed repeat hold did not publish the new card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$second")")" "Pick X or Y?" \
    "replacement card did not carry the new question"
  show=$(tasks_in "$home" show in-place --full)
  assert_contains "$show" "Reconciled by: firstmate" "changed repeat hold did not record supervisor in backlog: $show"
  assert_contains "$show" "Replaced question (Pick A or B?) with: Pick X or Y?" \
    "changed repeat hold did not record old and new questions in backlog: $show"

  # An answer typed on the old card (same stamp, lower occurrence) is never applied to the new card.
  jq -c --arg k "$first" 'map(if .key == $k then .status = "answered" | .answer = "A" | .acknowledged = false | .answeredAt = "2026-01-02T03:05:00Z" else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  printf 'key=%s\nmode=done\n' "$first" > "$home/state/quarterdeck/items/in-place.1.$STAMP.rec"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show in-place --full)
  assert_contains "$show" "hold_kind: captain" "stale answer on old in-place card resolved the replacement question: $show"
  assert_equals "open" "$(item_status "$home" "$second")" "stale answer closed the replacement card"
  pass "repeated hold records replacement on changed question, rolls back on record failure, ignores identical repeats, and blocks stale answers"
}

test_close_paths_send_decision_when_supported_and_omit_otherwise() {
  local home decision ev item out pr_url caps="resolve-reason resolve-decision"
  home=$(page_home close-decision)
  decision="$home/decision.txt"
  ev="$home/evidence.txt"
  printf 'Ship option A on Monday.\n' > "$decision"
  printf 'Kept existing retry window because CI stayed green.\n' > "$ev"

  # 1. Without resolve-decision capability, --decision is never sent.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold no-dec-cap --title "No dec cap" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold no-dec-cap failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close no-dec-cap --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close without resolve-decision cap failed"
  assert_not_contains "$(cat "$home/page.log")" "--decision" "passed --decision to a page without the flag"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:no-dec-cap:1:$STAMP")" "no-dec-cap was not closed"

  # 2. Supervisor reconcile close passes recorded evidence in --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-dec --title "Sup dec" \
    --reason "Still needed?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sup-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close sup-dec --evidence-file "$ev" --by dispatcher >/dev/null \
    || fail "reconcile close sup-dec failed"
  item=$(page_item "$home" "fm:testhome:sup-dec:1:$STAMP")
  assert_equals "dispatcher" "$(jq -r '.closedBy' <<<"$item")" "sup-dec wrong closedBy"
  assert_equals "Kept existing retry window because CI stayed green." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "reconcile close did not pass evidence as --decision: $item"

  # 3. Captain answer keeps --by captain and sends the recorded answer as --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold cap-dec --title "Cap dec" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold cap-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" answer cap-dec --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer cap-dec failed"
  item=$(page_item "$home" "fm:testhome:cap-dec:1:$STAMP")
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "captain answer lost --by captain"
  assert_equals "Ship option A on Monday." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "captain answer did not pass decision text: $item"

  # 4. Supersede passes the superseding question's title as --decision (direct and sync fallback).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold old-dec --title "Old question" \
    --reason "Old choice?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold old-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold new-dec --title "Choose the Monday rollout order" \
    --reason "New choice?" --repo sample --needs decision --option C --option D --recommend C >/dev/null \
    || fail "hold new-dec failed"
  cp "$home/state/quarterdeck/items/old-dec.1.$STAMP.rec" "$home/saved-old-dec.rec"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" supersede old-dec --by new-dec >/dev/null \
    || fail "supersede old-dec failed"
  item=$(page_item "$home" "fm:testhome:old-dec:1:$STAMP")
  assert_equals "Superseded by: Choose the Monday rollout order" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "supersede did not pass replacement title as --decision: $item"
  # Sync fallback for supersede also passes replacement title.
  jq -c --arg k "fm:testhome:old-dec:1:$STAMP" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy, .closedDecision) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-old-dec.rec" "$home/state/quarterdeck/items/old-dec.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync fallback for supersede failed"
  item=$(page_item "$home" "fm:testhome:old-dec:1:$STAMP")
  assert_equals "Superseded by: Choose the Monday rollout order" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "sync fallback for supersede did not pass replacement title: $item"

  # 5. In-place hold replacement passes the replacement evidence in --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rep-dec --title "Rep dec" \
    --reason "Old question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold rep-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rep-dec --reason "New question?" >/dev/null \
    || fail "replace rep-dec failed"
  item=$(page_item "$home" "fm:testhome:rep-dec:1:$STAMP")
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Replaced question (Old question?) with: New question?" \
    "in-place replacement did not pass decision text: $item"

  # 6. PR settlement passes the forge outcome in --decision.
  : > "$home/config/hold-pr-settle"
  pr_url="https://github.com/example/repo/pull/88"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold pr-dec --title "PR dec" \
    --reason "Wait for PR 88?" --repo sample --needs decision --option Merge --option Drop --recommend Merge >/dev/null \
    || fail "hold pr-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy pr-dec "$pr_url" merged close >/dev/null \
    || fail "pr-policy failed"
  mkdir -p "$home/data/pr-dec"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "pr-dec",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/pr-dec/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr pr-dec "$pr_url" >/dev/null \
    || fail "settle-pr pr-dec failed"
  item=$(page_item "$home" "fm:testhome:pr-dec:1:$STAMP")
  assert_equals "Forge PR merged: $pr_url" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "PR settlement did not pass forge outcome as --decision: $item"

  # 7. Supervisor fm-quarterdeck.sh settle requires --decision; captain settle may omit it.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold manual-settle --title "Manual settle" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold manual-settle failed"
  if out=$(FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" settle manual-settle 1 --reason "done" --by firstmate 2>&1); then
    fail "supervisor settle succeeded without --decision: $out"
  fi
  assert_contains "$out" "write what was decided as one short sentence the captain can read" \
    "supervisor settle refusal missing plain guidance: $out"
  assert_equals "open" "$(item_status "$home" "fm:testhome:manual-settle:1:$STAMP")" \
    "refused supervisor settle closed the card"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" settle manual-settle 1 --reason "done" --by firstmate \
    --decision "Chose option A after benchmark matched budget." >/dev/null \
    || fail "supervisor settle with --decision failed"
  item=$(page_item "$home" "fm:testhome:manual-settle:1:$STAMP")
  assert_equals "Chose option A after benchmark matched budget." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "supervisor settle did not record --decision: $item"

  # 8. Sync sends NO --decision when a resolution block recorded no decision text.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold blank-rec --title "Blank rec" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold blank-rec failed"
  printf 'Resolution recorded by fm-captain-hold.\nResolution mode: reconciled\nReconciled by: firstmate\n\nReconciliation evidence:\n\n' > "$home/blank-body.txt"
  tasks_in "$home" update blank-rec --body-file "$home/blank-body.txt" >/dev/null || fail "update blank-rec failed"
  tasks_in "$home" "done" blank-rec >/dev/null || fail "done blank-rec failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync blank-rec failed"
  assert_not_contains "$(cat "$home/page.log")" "--decision" "sync fabricated a --decision when none was recorded"
  item=$(page_item "$home" "fm:testhome:blank-rec:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "blank-rec was not closed"
  assert_equals "" "$(jq -r '.closedDecision // ""' <<<"$item")" "blank-rec got a fabricated closedDecision"

  # 9. Sync reads past a leading blank line in the recorded evidence.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold led-blank --title "Led blank" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold led-blank failed"
  printf 'Resolution recorded by fm-captain-hold.\nResolution mode: reconciled\nReconciled by: firstmate\n\nReconciliation evidence:\n\nKept the old window.\n' > "$home/led-body.txt"
  tasks_in "$home" update led-blank --body-file "$home/led-body.txt" >/dev/null || fail "update led-blank failed"
  tasks_in "$home" "done" led-blank >/dev/null || fail "done led-blank failed"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync led-blank failed"
  item=$(page_item "$home" "fm:testhome:led-blank:1:$STAMP")
  assert_equals "Kept the old window." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "sync lost the evidence behind a leading blank line: $item"

  pass "every close path sends recorded --decision when supported, omits when unsupported or unrecorded, and refuses supervisor settle without one"
}

test_overrule_reopen_restores_captain_call_and_wakes_owner() {
  local home ev key show item read_out result_file caps="wait response result-text resolve-reason resolve-decision"
  home=$(page_home overrule-reopen)
  ev="$home/evidence.txt"
  printf 'Deferred deploy until Monday because nightly checks were noisy.\n' > "$ev"

  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold deploy-win --title "Deploy window" \
    --reason "Should we deploy tonight?" --repo sample --needs decision \
    --option "Deploy tonight => ships fix today" --option "Wait until Monday => avoids weekend risk" \
    --recommend "Wait until Monday" >/dev/null || fail "hold deploy-win failed"
  key="fm:testhome:deploy-win:1:$STAMP"

  # Supervisor closes it with a recorded decision; local .rec is deleted.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close deploy-win --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close deploy-win failed"
  [ ! -e "$home/state/quarterdeck/items/deploy-win.1.$STAMP.rec" ] || fail "retire left local .rec behind"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "deploy-win was not closed on page"
  assert_equals "Deferred deploy until Monday because nightly checks were noisy." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "closed card did not keep decision: $item"

  # Captain clicks Overrule with his words.
  FAKE_QUARTERDECK_NOW="2026-01-02T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Deploy tonight anyway; the failing test is flaky."
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null

  # 1. Backlog call is restored with the captain's words recorded as his and original options intact.
  show=$(tasks_in "$home" show deploy-win --full)
  assert_contains "$show" "state: queued" "overrule did not reopen the closed task: $show"
  assert_contains "$show" "hold_kind: captain" "overrule did not restore captain hold: $show"
  assert_contains "$show" "Captain overruled supervisor close" "overrule did not attribute words to captain: $show"
  assert_contains "$show" "Deploy tonight anyway; the failing test is flaky." "overrule did not record captain words: $show"
  assert_contains "$show" 'Captain hold options: [\"Deploy tonight\",\"Wait until Monday\"]' "overrule lost options: $show"
  assert_contains "$show" "Recommendation: Wait until Monday" "overrule lost recommendation: $show"

  # 2. Quarterdeck reopened card is updated in place (no duplicate card), acknowledged, and has a result line.
  assert_equals "1" "$(jq 'length' "$home/page.json")" "overrule minted a duplicate card: $(cat "$home/page.json")"
  item=$(page_item "$home" "$key")
  assert_equals "open" "$(jq -r '.status' <<<"$item")" "reopened card did not stay open: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "reopen was not acknowledged: $item"
  assert_equals "2026-01-02T05:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "reopen ack missed responseId: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "reopened with your words" "reopen result line missing: $item"
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "Deploy tonight anyway; the failing test is flaky." \
    "reopened card body did not include captain words: $item"

  # 3. Owner was woken and `read` explains to act on the captain's words and ask again only if unsettled.
  assert_contains "$(cat "$home/state/.wake-queue")" "procevent quarterdeck quarterdeck-testhome" \
    "overrule did not wake the owner: $(cat "$home/state/.wake-queue")"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Deploy tonight anyway' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for reopen"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read failed"
  assert_contains "$read_out" "reopen" "read output did not identify reopen: $read_out"
  assert_contains "$read_out" "ask again only when they do not settle it" "read output missing guidance: $read_out"
  assert_contains "$read_out" "Deploy tonight anyway; the failing test is flaky." "read output missing captain words: $read_out"

  # 4. Settling the reopened call as the captain closes THAT exact card under captain (never the overruled supervisor close).
  local ans="$home/overrule-ans.txt"
  printf 'Deploy tonight anyway; the failing test is flaky.\n' > "$ans"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" answer deploy-win --decision-file "$ans" --source "Quarterdeck overrule" >/dev/null \
    || fail "answering reopened task failed"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "answering reopened task did not close reopened card: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answering reopened task credited old supervisor instead of captain: $item"
  assert_equals "Deploy tonight anyway; the failing test is flaky." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "answering reopened task did not record captain decision: $item"

  # 5. Reopen delivered via wait event (not list) also works when .rec is absent.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold wait-overrule --title "Wait overrule" \
    --reason "Pick X or Y?" --repo sample --needs decision --option X --option Y --recommend X >/dev/null \
    || fail "hold wait-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close wait-overrule --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile wait-overrule failed"
  key="fm:testhome:wait-overrule:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-02T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Use Y instead."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS="$caps" \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show wait-overrule --full)
  assert_contains "$show" "hold_kind: captain" "wait-delivered reopen did not restore hold: $show"
  assert_contains "$show" "Use Y instead." "wait-delivered reopen did not record captain words: $show"

  # 6. Closed secondmate home tells main home on Overrule instead of waking itself.
  local parent closed main_notes
  closed=$(page_home overrule-closed)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold sm-overrule --title "Secondmate question" \
    --reason "Ship patch?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold sm-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close sm-overrule --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile sm-overrule failed"
  key="fm:testhome:sm-overrule:1:$STAMP"
  rm -f -- "$closed/state/.wake-queue"
  FAKE_QUARTERDECK_NOW="2026-01-02T07:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$key" "Please ship it now."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$closed" show sm-overrule --full)
  assert_contains "$show" "hold_kind: captain" "closed secondmate overrule did not restore hold: $show"
  assert_contains "$show" "Please ship it now." "closed secondmate overrule did not record words: $show"
  [ ! -s "$closed/state/.wake-queue" ] || fail "closed secondmate was woken on overrule: $(cat "$closed/state/.wake-queue")"
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Please ship it now." "closed secondmate overrule did not notify main home: $main_notes"

  # 7. Overrule on a superseded older card never takes over a newer open question on that task,
  # and Overrule after a PR-settlement release restores the original formatted question from the card body.
  : > "$home/config/hold-pr-settle"
  local pr_url="https://github.com/example/repo/pull/91" orig_q old_key new_key
  orig_q=$(printf 'Should we enable the retry back-off?\n\nContext\n- Option A keeps 5s.\n- Option B raises it to 30s.')
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rel-overrule --title "Retry backoff" \
    --reason "$orig_q" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold rel-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy rel-overrule "$pr_url" merged release >/dev/null \
    || fail "pr-policy rel-overrule failed"
  mkdir -p "$home/data/rel-overrule"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "rel-overrule",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/rel-overrule/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr rel-overrule "$pr_url" >/dev/null \
    || fail "settle-pr rel-overrule failed"
  old_key="fm:testhome:rel-overrule:1:$STAMP"
  # Overrule after release close restores the original formatted question (not just the title).
  FAKE_QUARTERDECK_NOW="2026-01-02T08:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Keep discussing this."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$old_key")
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "Should we enable the retry back-off?" \
    "overrule after release lost the original question: $item"
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "- Option B raises it to 30s." \
    "overrule after release lost question formatting: $item"

  # Overruling an older card while a newer question is open leaves the newer question untouched,
  # closes the old card again with a plain one-sentence reason, and marks the capture NOT APPLIED.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-guard --title "Sup guard" \
    --reason "Old question Q1?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold sup-guard Q1 failed"
  old_key="fm:testhome:sup-guard:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-guard --reason "New question Q2?" >/dev/null \
    || fail "replace sup-guard Q2 failed"
  new_key="fm:testhome:sup-guard:2:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-02T09:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Wait about Q1."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "open" "$(item_status "$home" "$new_key")" "overruling old card closed newer Q2 card"
  assert_contains "$(jq -r '.body // ""' <<<"$(page_item "$home" "$new_key")")" "New question Q2?" \
    "overruling old card overwrote Q2 body"
  item=$(page_item "$home" "$old_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "declined overrule left old card open: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "a newer question is already open" \
    "overruling old card did not explain it was not applied: $item"
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Not reopened: a newer question is already open on task sup-guard; your words were sent to the owner." \
    "declined overrule did not close old card with a plain one-sentence decision: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Wait about Q1' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for declined overrule"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read declined overrule failed"
  assert_contains "$read_out" "NOT APPLIED:" "declined overrule read output did not say NOT APPLIED: $read_out"
  assert_contains "$read_out" "Wait about Q1." "declined overrule read output dropped captain words: $read_out"
  show=$(tasks_in "$home" show sup-guard --full)
  assert_not_contains "$show" "Wait about Q1." "overruling old card polluted newer open Q2 task: $show"

  pass "Overrule (reopen) restores the captain call with his words, updates the reopened card in place, and wakes the owner"
}

test_overrule_currency_replay_and_sibling_ids() {
  local home ev ev2 old_key new_key item show result_file read_out parent closed main_notes capture
  local caps="wait response result-text resolve-reason resolve-decision"
  home=$(page_home overrule-currency)
  ev="$home/ev1.txt"
  ev2="$home/ev2.txt"
  printf 'First supervisor close evidence.\n' > "$ev"
  printf 'Second supervisor close evidence.\n' > "$ev2"
  : > "$home/config/hold-pr-settle"

  # 1. Q1 released via PR settlement, Q2 asked (--new-question) and closed, then Q1 overruled:
  # declined safely, Q1 closed again, Q2 not restored under Q1, and capture read says NOT APPLIED.
  local pr_url="https://github.com/example/repo/pull/92"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold closed-q2 --title "Closed Q2" \
    --reason "Original question Q1?" --repo sample --needs decision --option Alpha --option Beta --recommend Alpha >/dev/null \
    || fail "hold closed-q2 Q1 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy closed-q2 "$pr_url" merged release >/dev/null \
    || fail "pr-policy closed-q2 failed"
  mkdir -p "$home/data/closed-q2"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "closed-q2",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/closed-q2/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr closed-q2 "$pr_url" >/dev/null \
    || fail "settle-pr closed-q2 failed"
  old_key="fm:testhome:closed-q2:1:$STAMP"
  FM_CAPTAIN_HOLD_NOW="2026-01-03T04:05:06Z" FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold closed-q2 \
    --new-question --reason "Newer question Q2?" --needs decision --option Gamma --option Delta --recommend Gamma >/dev/null \
    || fail "hold closed-q2 Q2 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close closed-q2 --evidence-file "$ev2" --by firstmate >/dev/null \
    || fail "reconcile close closed-q2 Q2 failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Reopen stale Q1 please."
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$old_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "overruling Q1 after closed Q2 left Q1 open: $item"
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Not reopened: a newer captain question already superseded card $old_key" \
    "declined stale Q1 did not explain supersession: $item"
  show=$(tasks_in "$home" show closed-q2 --full)
  assert_contains "$show" "state: done" "overruling stale Q1 reopened task after closed Q2: $show"
  assert_not_contains "$show" "Reopen stale Q1 please." "overruling stale Q1 wrote its words onto closed Q2: $show"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Reopen stale Q1 please' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for closed-q2 declined overrule"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read closed-q2 failed"
  assert_contains "$read_out" "NOT APPLIED:" "read for closed-q2 did not say NOT APPLIED: $read_out"
  assert_contains "$read_out" "Reopen stale Q1 please." "read for closed-q2 dropped captain words: $read_out"

  # 2. Replay of an already-applied Overrule after success while a newer question is open
  # does not overwrite the old card's result or tell main it was not applied.
  closed=$(page_home overrule-replay-closed)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold replay-ok --title "Replay ok" \
    --reason "Original replay Q1?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold replay-ok failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close replay-ok --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile replay-ok failed"
  old_key="fm:testhome:replay-ok:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-03T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$old_key" "Reopen this once."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Reopen this once." "initial overrule did not notify main"
  assert_contains "$(jq -r '.result // ""' <<<"$(page_item "$closed" "$old_key")")" "reopened with your words" \
    "initial overrule did not record success result"
  # Newer question Q2 replaces Q1 in place (after original close + replacement reconcile, occurrence is 3).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold replay-ok --reason "Replacement Q2?" >/dev/null \
    || fail "replace replay-ok Q2 failed"
  new_key="fm:testhome:replay-ok:3:$STAMP"
  capture=$(find "$closed/state" -type f -name '*.result' -exec grep -l 'Reopen this once' {} + | head -n 1)
  [ -n "$capture" ] || fail "no capture file to replay for replay-ok"
  FAKE_QUARTERDECK_CAPS="$caps" replay_capture "$closed" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "open" "$(item_status "$closed" "$new_key")" "replay closed newer Q2 card"
  assert_contains "$(jq -r '.result // ""' <<<"$(page_item "$closed" "$old_key")")" "reopened with your words" \
    "replay overwrote the old card's success result: $(page_item "$closed" "$old_key")"
  assert_equals "$main_notes" "$(inbox_notes "$parent")" "replay sent a bogus not-applied note to main"

  # 3. Dotted sibling task id (x and x.1): an open card on x.1 never blocks reopening x.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold x --title "Task x" \
    --reason "Question on x?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold x failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold x.1 --title "Task x.1" \
    --reason "Question on x.1?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold x.1 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close x --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close x failed"
  old_key="fm:testhome:x:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-03T07:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Actually reopen x."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show x --full)
  assert_contains "$show" "hold_kind: captain" "open sibling x.1 blocked reopening x: $show"
  assert_contains "$show" "Actually reopen x." "reopening x lost captain words: $show"
  assert_equals "open" "$(item_status "$home" "fm:testhome:x.1:1:$STAMP")" "reopening x affected sibling x.1"

  # 4. Re-overruling the same card twice (close -> overrule -> close again -> overrule again) still succeeds.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold reoverrule --title "Reoverrule" \
    --reason "Keep retrying?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold reoverrule failed"
  old_key="fm:testhome:reoverrule:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reoverrule --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "first close reoverrule failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T08:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "First overrule."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show reoverrule --full)" "First overrule." "first overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reoverrule --evidence-file "$ev2" --by firstmate >/dev/null \
    || fail "second close reoverrule failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T09:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Second overrule."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show reoverrule --full)
  assert_contains "$show" "hold_kind: captain" "second overrule on same card was declined: $show"
  assert_contains "$show" "Second overrule." "second overrule lost captain words: $show"

  pass "Overrule enforces single currency across closed Q2, safe replay, dotted sibling ids, and repeated overrules of one card"
}

test_orphan_responses_without_record_file_are_never_dropped() {
  local home ev key item show wake_before wake_after result_file read_out parent closed main_notes
  local caps="wait response result-text resolve-reason resolve-decision snooze"
  home=$(page_home orphan-responses)
  ev="$home/ev.txt"
  printf 'Closed by supervisor on initial check.\n' > "$ev"

  # 1. Answered + unacknowledged reopen + no record file:
  # closed card is reopened with W1, then answered with W2 before the listener runs.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold reopen-ans --title "Reopen then answer" \
    --reason "Which fix should ship?" --repo sample --needs decision --option Parser --option Refactor --recommend Parser >/dev/null \
    || fail "hold reopen-ans failed"
  key="fm:testhome:reopen-ans:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reopen-ans --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close reopen-ans failed"
  [ ! -e "$home/state/quarterdeck/items/reopen-ans.1.$STAMP.rec" ] || fail "rec should be absent after close"
  FAKE_QUARTERDECK_NOW="2026-01-04T01:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Hold off on the refactor"
  FAKE_QUARTERDECK_NOW="2026-01-04T01:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Actually ship only the parser fix"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show reopen-ans --full)
  assert_contains "$show" "state: queued" "answered reopened orphan did not reopen task: $show"
  assert_contains "$show" "hold_kind: captain" "answered reopened orphan did not restore captain hold: $show"
  assert_contains "$show" "Actually ship only the parser fix" "answered reopened orphan lost latest answer: $show"
  assert_contains "$show" "Earlier overrule: Hold off on the refactor" "answered reopened orphan lost earlier overrule: $show"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "answered reopened orphan stayed in Waiting: $item"
  assert_equals "true" "$(jq -r '.acknowledged' <<<"$item")" "answered reopened orphan was not acked: $item"
  assert_equals "2026-01-04T01:05:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "answered reopened orphan acked wrong response: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answered reopened orphan lost captain attribution: $item"
  assert_equals "Actually ship only the parser fix" "$(jq -r '.closedDecision // ""' <<<"$item")" "answered reopened orphan lost decision text: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "received your response" "answered reopened orphan missing result: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Actually ship only the parser fix' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no capture file for answered reopened orphan"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read failed"
  assert_contains "$read_out" "CAPTAIN ANSWER: Actually ship only the parser fix" "read missing latest answer: $read_out"
  assert_contains "$read_out" "EARLIER OVERRULE: Hold off on the refactor" "read missing earlier overrule: $read_out"
  # Running listener again must not double-handle or wake again.
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  wake_after=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_equals "$wake_before" "$wake_after" "second poll double-handled answered reopened orphan"

  # 1b. Same answered + unacknowledged reopen + no record file on a closed secondmate home notifies main once.
  closed=$(page_home orphan-closed-sm)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold sm-reopen-ans --title "SM reopen ans" \
    --reason "Deploy now?" --repo sample --needs decision --option Now --option Later --recommend Later >/dev/null \
    || fail "hold sm-reopen-ans failed"
  key="fm:testhome:sm-reopen-ans:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close sm-reopen-ans --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile sm-reopen-ans failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T02:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$key" "Wait, I want to look."
  FAKE_QUARTERDECK_NOW="2026-01-04T02:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" answer "$key" "Go ahead and deploy now."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Go ahead and deploy now." "closed SM did not send latest answer to main: $main_notes"
  assert_contains "$main_notes" "Earlier overrule: Wait, I want to look." "closed SM did not send earlier overrule to main: $main_notes"
  assert_equals "closed" "$(item_status "$closed" "$key")" "closed SM left answered orphan in Waiting"
  rm -f "$closed/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  assert_equals "$main_notes" "$(inbox_notes "$parent")" "closed SM double-notified main on second poll"

  # 2a. Plain answer with no record file on a closed task (no reopen).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-closed --title "Orphan closed" \
    --reason "Check rotation?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold orphan-closed failed"
  key="fm:testhome:orphan-closed:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-closed --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-closed failed"
  jq -c --arg k "$key" 'map(if .key == $k then .status = "answered" | .answer = "Check log rotation too" | .acknowledged = false | .answeredAt = "2026-01-04T03:00:00Z" | .responseId = "2026-01-04T03:00:00Z" else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "plain orphan answer on closed task stayed open: $item"
  assert_equals "true" "$(jq -r '.acknowledged' <<<"$item")" "plain orphan answer on closed task was not acked: $item"
  assert_equals "2026-01-04T03:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "plain orphan answer acked wrong id: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "sent to the owner" "plain orphan answer missing result: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Check log rotation too' {} + | head -n 1)
  [ -n "$result_file" ] || fail "plain orphan answer on closed task produced no capture"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "plain orphan answer double-handled"

  # 2b. Plain answer with no record file on an open task (record file missing).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-open --title "Orphan open" \
    --reason "Pick batch size?" --repo sample --needs decision --option Small --option Large --recommend Small >/dev/null \
    || fail "hold orphan-open failed"
  key="fm:testhome:orphan-open:1:$STAMP"
  rm -f "$home/state/quarterdeck/items/orphan-open.1.$STAMP.rec"
  FAKE_QUARTERDECK_NOW="2026-01-04T04:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Use the smaller batch size"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-open --full)
  assert_contains "$show" "Use the smaller batch size" "plain orphan answer on open task lost words: $show"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "plain orphan answer on open task stayed in Waiting: $item"
  assert_equals "2026-01-04T04:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "plain orphan open acked wrong id: $item"

  # 3a. Reopen + human snooze with no record file delivered in wait batch.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-snooze --title "Orphan snooze" \
    --reason "Schedule cleanup?" --repo sample --needs decision --option Now --option Later --recommend Later >/dev/null \
    || fail "hold orphan-snooze failed"
  key="fm:testhome:orphan-snooze:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-snooze --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-snooze failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Need a week"
  FAKE_QUARTERDECK_NOW="2026-01-04T05:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" snooze "$key" --until 2099-03-04
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS="$caps" \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-snooze --full)
  assert_contains "$show" "hold_kind: captain" "orphan reopen+snooze did not reopen task: $show"
  assert_contains "$show" "hold_until: 2099-03-04" "orphan reopen+snooze did not defer task: $show"
  assert_contains "$show" "Earlier overrule: Need a week" "orphan reopen+snooze lost overrule words: $show"
  item=$(page_item "$home" "$key")
  assert_equals "true" "$(jq -r '.snoozeAcknowledged' <<<"$item")" "orphan reopen+snooze did not ack snooze: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "orphan reopen+snooze did not ack reopen: $item"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "orphan reopen+snooze double-handled"

  # 3b. Reopen + recheck with no record file.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-recheck --title "Orphan recheck" \
    --reason "Is staging still broken?" --repo sample --needs decision --option Fix --option Ignore --recommend Fix >/dev/null \
    || fail "hold orphan-recheck failed"
  key="fm:testhome:orphan-recheck:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-recheck --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-recheck failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Still happening?"
  FAKE_QUARTERDECK_NOW="2026-01-04T06:05:00Z" FAKE_QUARTERDECK_ACTION=recheck FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Check staging now"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-recheck --full)
  assert_contains "$show" "hold_kind: captain" "orphan reopen+recheck did not reopen task: $show"
  assert_contains "$show" "Check staging now" "orphan reopen+recheck lost recheck text: $show"
  assert_contains "$show" "Earlier overrule: Still happening?" "orphan reopen+recheck lost overrule text: $show"
  item=$(page_item "$home" "$key")
  assert_equals "true" "$(jq -r '.recheckAcknowledged' <<<"$item")" "orphan reopen+recheck did not ack recheck: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "orphan reopen+recheck did not ack reopen: $item"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "orphan reopen+recheck double-handled"

  pass "unacknowledged answer, re-check, and snooze on cards with no local record (including answered reopen) are handed over once and never dropped"
}

test_retire_passes_reason_and_by_when_supported_and_falls_back_otherwise
test_only_a_resolution_for_this_question_closes_its_card
test_an_unapplied_answer_refuses_a_replacement
test_a_failed_settle_never_reuses_a_replaced_card
test_settle_never_credits_an_older_card_to_the_captain
test_failed_rehold_leaves_kept_card_open_with_no_record
test_repeated_hold_question_change_records_replacement_and_identical_is_noop
test_close_paths_send_decision_when_supported_and_omit_otherwise
test_overrule_reopen_restores_captain_call_and_wakes_owner
test_overrule_currency_replay_and_sibling_ids
test_orphan_responses_without_record_file_are_never_dropped
test_suite_wrote_nothing_outside_temp_quarterdeck_home
