#!/usr/bin/env bash
# tests/quarterdeck-helpers.sh - shared fixtures for the Quarterdeck suites,
# tests/fm-quarterdeck.test.sh and tests/fm-quarterdeck-*.test.sh.
# The page command is a fake on PATH that keeps its items in one JSON file.
#
# Source this from a Quarterdeck test file:
#   # shellcheck source=tests/quarterdeck-helpers.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"
# and end the file with require_no_writes_outside_quarterdeck_home.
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
    attention-axi-web work-axi systemctl tailscale; do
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
replay_tasks_axi_probes "$TMP_ROOT/replaybin"
export PATH="$GUARD_BIN:$TMP_ROOT/replaybin:$PATH"

# The fake page command. FAKE_QUARTERDECK_CAPS lists the optional features its
# help declares (action, actions, priority-actions, snooze, raised-at, topic, made-row, wait,
# response, result-text, result-status, context, about); every call is logged. Like the real command, it refuses a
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
[ ! -e "${store%/*}/plan-down" ] || { echo "error: database is locked" >&2; exit 1; }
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
    case "$caps" in *" made-row "*) printf '  --made-row  this ask added the row\n' ;; esac
    case "$caps" in *" context "*) printf '  --context <v>  question and option meanings as JSON\n' ;; esac
    case "$caps" in *" about "*) printf '  --about <v>  the work item it is about\n' ;; esac
    case "$caps" in *" needs-words "*) printf '  --needs-words <v>  option label that needs words\n' ;; esac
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
    case "$caps" in *" result-status "*) printf '  --status <v>  done or failed\n' ;; esac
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
    if [ -f "${store%/*}/page-refuse" ]; then
      rc=$(sed -n '1p' "${store%/*}/page-refuse")
      tail -n +2 "${store%/*}/page-refuse"
      exit "${rc:-2}"
    fi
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
        --made-row)
          case "$caps" in *" made-row "*) ;; *) echo "unknown flag --made-row" >&2; exit 2 ;; esac
          item=$(jq -c '.madeRow = true' <<<"$item"); shift ;;
        --needs-words)
          case "$caps" in *" needs-words "*) ;; *) echo "unknown flag $1" >&2; exit 2 ;; esac
          item=$(jq -c --arg v "$2" '.needsWords += [$v]' <<<"$item"); shift 2 ;;
        --context|--about)
          case "$caps" in *" ${1#--} "*) ;; *) echo "unknown flag $1" >&2; exit 2 ;; esac
          item=$(jq -c --arg f "${1#--}" --arg v "$2" '.[$f] = $v' <<<"$item"); shift 2 ;;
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
    # FAKE_QUARTERDECK_LATE=<key>=<answer> is an answer that lands after the first list.
    if [ -n "${FAKE_QUARTERDECK_LATE:-}" ]; then
      if [ -e "$store.listed" ]; then
        late=$FAKE_QUARTERDECK_LATE
        FAKE_QUARTERDECK_LATE='' "$0" answer "${late%%=*}" "${late#*=}"
      else
        : > "$store.listed"
      fi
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
    picks=null keep=0
    act=${FAKE_QUARTERDECK_ACTION:-}
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --action) act=$2; shift 2 ;;
        --pick) picks=$(jq -cn --arg p "$2" '[$p]'); shift 2 ;;
        --keep-open) keep=1; shift ;;
        *) shift ;;
      esac
    done
    resp=''
    has_wait=0
    case "$caps" in *" response "*) resp="resp-$RANDOM" ;; esac
    case "$caps" in *" wait "*) has_wait=1 ;; esac
    save "$(jq -c --arg k "$k" --arg a "$a" --arg resp "$resp" --arg act "$act" --argjson picks "$picks" --argjson keep "$keep" \
      --arg now_override "${FAKE_QUARTERDECK_NOW:-}" --argjson has_wait "$has_wait" '
      map(if .key == $k then
            (if $now_override != "" then $now_override else (now | todate) end) as $ts
            | if $act == "recheck" and $has_wait == 1 then
                .answerAction = "recheck"
                | .recheckRequestedAt = $ts
                | .recheckText = $a
                | .recheckAcknowledged = false
                | .responseId = $ts
              else
                .status = (if $keep == 1 then "open" else "answered" end)
                | (if $picks != null then .picks = $picks else del(.picks) end)
                | .answer = $a | .acknowledged = false
                | del(.result, .resultStatus, .resultResponse)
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
    k=$1; shift; r=''; t=''; st=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --response)
          [ "$#" -ge 2 ] || { echo "error: --response requires a value" >&2; exit 2; }
          r=$2; shift 2 ;;
        --text)
          case "$caps" in *" result-text "*) ;; *) echo "error: unknown flag --text for 'result'" >&2; exit 2 ;; esac
          [ "$#" -ge 2 ] || { echo "error: --text requires a value" >&2; exit 2; }
          t=$2; shift 2 ;;
        --status)
          case "$caps" in *" result-status "*) ;; *) echo "error: unknown flag --status for 'result'" >&2; exit 2 ;; esac
          [ "$#" -ge 2 ] || { echo "error: --status requires a value" >&2; exit 2; }
          st=$2; shift 2 ;;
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
    save "$(jq -c --arg k "$k" --arg r "$r" --arg l "$t" --arg st "$st" 'map(if .key == $k then .result = $l
      | (if $st != "" then .resultStatus = $st else del(.resultStatus) end)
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
  cat > "$home/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 3
SH
  cat > "$home/fakebin/firstmate-quarterdeck-web" <<'SH'
#!/usr/bin/env bash
exit 127
SH
  cat > "$home/fakebin/tailscale" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/systemctl" "$home/fakebin/firstmate-quarterdeck-web" \
    "$home/fakebin/tailscale"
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

# A stand-in Plan for homes with `questions=plan`. Its questions are the fake
# page's own items, as in the real store; its work and holds are in
# <home>/plan.json. <home>/plan-down makes it and the page fail, and
# <home>/plan-slow makes it hang. Tests never reach the real Plan: the guard
# directory holds a tripwire of the same name.
plan_home() {  # <name> [<known-work-id>...]
  local home
  home=$(page_home "$1" $'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\nquestions=plan')
  shift
  mkdir -p "$home/ledger"
  jq -cn --arg entry "Test=$home" '{questionsSource: "work-db", fleetHomes: [$entry]}' > "$home/ledger/config.json"
  : > "$home/work.sqlite"
  jq -cn '[$ARGS.positional[] | {key: ., value: {holds: []}}] | from_entries' --args -- "$@" > "$home/plan.json"
  cat > "$home/fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
home=$(cd "$(dirname "$0")/.." && pwd)
store=$home/page.json plan=$home/plan.json
case " $* " in *" --help "*)
  [ "$1" != ask ] || [ ! -e "$home/plan-needs-words" ] || echo '  --needs-words <v>  option label that needs words'
  exit 0 ;;
esac
printf '%s\n' "$*" >> "$home/plan.log"
[ ! -e "$home/plan-slow" ] || exec sleep 30
[ ! -e "$home/plan-down" ] || { echo "error: database is locked" >&2; exit 1; }
[ -f "$store" ] || printf '[]\n' > "$store"
save() { printf '%s\n' "$2" > "$1.tmp" && mv "$1.tmp" "$1"; }
item() { jq -c --arg k "$1" '[.[] | select(.key == $k)][0] // empty' "$store"; }
patch() { save "$store" "$(jq -c --arg k "$1" --argjson p "$2" 'map(if .key == $k then . + $p else . end)' "$store")"; }
known() { jq -e --arg k "$1" 'has($k)' "$plan" >/dev/null || { echo "error: unknown work item \"$1\"" >&2; exit 1; }; }
decision() {
  local it
  it=$(item "$1")
  [ -n "$it" ] || { echo "error: unknown decision \"$1\"" >&2; exit 1; }
  jq -c '{decision: {public_key: .key, answer, answered_at: .answeredAt,
    state: (if .status == "closed" then (if .answer == null then "withdrawn" else "answered" end) else .status end)}}' <<<"$it"
}
cmd=$1; shift
ref=${1:-}
case "$cmd" in
  home) jq -cn --arg p "$home" '{homes: [{name: "Test", host: null, records_path: $p}]}'; exit 0 ;;
  decision) decision "$2"; exit 0 ;;
esac
shift
declare -A f=()
options='[]'
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) shift ;;
    --option) options=$(jq -c --arg v "$2" '. + [$v]' <<<"$options"); shift 2 ;;
    --stopped-by-team) f[team]=1; shift ;;
    --needs-words) words=$(jq -c --arg v "$2" '. + [$v]' <<<"${words:-[]}"); shift 2 ;;
    --*) f[${1#--}]=$2; shift 2 ;;
    *) f[kind]=$1; shift ;;
  esac
done
case "$cmd" in
  ask)
    known "$ref"
    if [ -f "$home/plan-refuse" ]; then
      rc=$(sed -n '1p' "$home/plan-refuse")
      tail -n +2 "$home/plan-refuse"
      exit "${rc:-2}"
    fi
    k=${f[public-key]}
    new=$(jq -cn --arg k "$k" --arg w "$ref" --arg t "${f[title]}" --arg q "${f[question]}" --arg n "${f[needs]:-decision}" \
      --argjson o "$options" --argjson nw "${words:-null}" '{key: $k, work: $w, title: $t, question: $q, needs: $n, meanings: $o}
        + if $nw then {needsWords: $nw} else {} end')
    old=$(item "$k")
    if [ -n "$old" ]; then
      jq -en --argjson a "$old" --argjson b "$new" '$a + $b == $a and $a.status == "open"' >/dev/null \
        || { echo 'error: UNIQUE constraint failed: decisions.public_key' >&2; exit 1; }
      echo '{"created":false}'
      exit 0
    fi
    save "$store" "$(jq -c --argjson n "$new" '. + [$n + {status: "open", acknowledged: false, answer: null, options: [], links: [], actions: []}]' "$store")"
    echo '{"created":true}' ;;
  answer)
    decision "$ref" >/dev/null || exit 1
    patch "$ref" "$(jq -cn --arg a "${f[answer]}" '{status: "answered", answer: $a, answeredAt: (now | todate), acknowledged: false}')"
    decision "$ref" ;;
  snooze) decision "$ref" >/dev/null || exit 1; patch "$ref" "$(jq -cn --arg u "${f[until]}" '{snoozedUntil: $u, snoozedBy: "session"}')"; echo '{}' ;;
  withdraw)
    decision "$ref" | jq -e '.decision.state == "open"' >/dev/null || { echo "error: not open" >&2; exit 1; }
    patch "$ref" "$(jq -cn --arg r "${f[reason]}" --arg b "${f[by]}" --arg d "${f[decision]:-}" '{status: "closed", closeReason: $r, closedBy: $b, closedDecision: $d}')"
    echo '{}' ;;
  result) decision "$ref" >/dev/null || exit 1; patch "$ref" "$(jq -cn --arg t "${f[text]}" '{result: $t}')"; echo '{}' ;;
  show) known "$ref"; jq -c --arg k "$ref" '{item: {key: $k}, holds: .[$k].holds}' "$plan" ;;
  hold)
    known "$ref"
    refuse() { jq -cn --arg e "$1" '{error: $e}'; exit 2; }
    [ ! -f "$home/hold-refuse" ] || refuse "$(cat "$home/hold-refuse")"
    [ -z "${f[until]:-}" ] || [[ "${f[until]}" > "$(date +%Y-%m-%d)" ]] || refuse "--until ${f[until]} has come already: give a later day"
    [ -n "${f[until]:-}" ] || { [ -n "${f[asked]:-}" ] && [ "${f[kind]}" != external ]; } || refuse 'a hold needs what ends it'
    [ "${f[kind]}" != parked ] || [ -n "${f[team]:-}${f[asked]:-}" ] || refuse 'a parked hold needs who stopped it'
    [ -z "${f[team]:-}" ] || { [ "${f[kind]}" = parked ] && [ -z "${f[asked]:-}" ]; } || refuse 'pass only one of --stopped-by-team and --asked'
    save "$plan" "$(jq -c --arg k "$ref" --arg kind "${f[kind]}" --arg r "${f[reason]}" --arg u "${f[until]:-}" --arg a "${f[asked]:-}" '
      .[$k].holds += [{id: ((.[$k].holds | length) + 1), kind: $kind, reason: $r, until: (if $u == "" then null else $u end),
        asked: (if $a == "" then null else $a end), released_at: null}]' "$plan")"
    echo '{}' ;;
  release)
    known "$ref"
    save "$plan" "$(jq -c --arg k "$ref" --arg kind "${f[kind]:-}" --arg id "${f[id]:-}" '
      .[$k].holds |= map(if (if $id == "" then .kind == $kind else "\(.id)" == $id end) and .released_at == null then .released_at = "2026-01-02T03:04:05Z" else . end)' "$plan")"
    echo '{}' ;;
  import|check) echo '{}' ;;
  ready) [ -e "$home/plan-ready.json" ] || { echo "error: unknown command $cmd" >&2; exit 2; }; cat "$home/plan-ready.json" ;;
  *) echo "error: unknown command $cmd" >&2; exit 2 ;;
esac
SH
  chmod +x "$home/fakebin/work-axi"
  printf '%s\n' "$home"
}

# <args...> run with this home's stand-in Plan in reach.
in_plan() {  # <home> <function> <args...>
  local home=$1 fn=$2
  shift 2
  WORK_DB_PATH="$home/work.sqlite" FAKE_QUARTERDECK_CAPS="${FAKE_QUARTERDECK_CAPS:-wait response snooze context about resolve-reason resolve-decision result-text}" \
    "$fn" "$home" "$@"
}

plan_open_holds() {  # <home> <work-id>: reasons, one per line
  jq -r --arg k "$2" '.[$k].holds[] | select(.released_at == null) | .reason' "$1/plan.json"
}

ready_ids_in() {  # <home>
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" FM_DATA_OVERRIDE="$1/data" "$ROOT/bin/fm-tasks-axi.sh" ready \
    | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); printf "%s ", $0; next } { r = 0 }'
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

item_status() {  # <home> <key>
  jq -r '.status // "absent"' <<<"$(page_item "$1" "$2")"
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

# The stand-in lifecycle command logs what it was asked in the home that asked.
# It fails, as a relaunch can, while that home holds control.fail.
CONTROL_STUB="$TMP_ROOT/control-bin/fm-control.sh"
mkdir -p "$TMP_ROOT/control-bin"
cat > "$CONTROL_STUB" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/control.log"
[ ! -e "$FM_HOME/control.fail" ]
SH
chmod +x "$CONTROL_STUB"
export FM_IDLE_EXIT_CONTROL_BIN="$CONTROL_STUB" FM_IDLE_EXIT_INLINE=1

# comment_on <home> <key> <words> [<time>]: a question or a comment, sent from
# the page's comment box, which leaves the card open.
comment_on() {
  FAKE_QUARTERDECK_NOW="${4:-}" page_cli "$1" answer "$2" "$3" --keep-open
}

# One tick of the main home's watcher over the closed mate <home>, with a stand-in
# for the terminal program. Prints what was asked of
# that command, so nothing printed means the session stays closed.
main_home_tick() {  # <main> <home>
  local main=$1 home=$2 bin=$1/tickbin
  mkdir -p "$bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/tmux"
  chmod +x "$bin/tmux"
  : > "$main/control.log"
  printf 'window=fm:fm-mate\nkind=secondmate\nharness=claude\nworktree=%s\nhome=%s\n' "$home" "$home" > "$main/state/mate.meta"
  PATH="$bin:$PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$main" FM_STATE_OVERRIDE="$main/state" FM_CONFIG_OVERRIDE="$main/config" \
    FM_IDLE_EXIT_LISTEN_BIN=true \
    "$ROOT/bin/fm-idle-exit.sh" tick >/dev/null || return 1
  cat "$main/control.log"
}

# The closed mate <home> was given its own wake for the captain's press, the
# main home was told nothing, and the session was started once, before any tick.
assert_closed_home_starts() {  # <main> <home> <what>
  assert_contains "$(cat "$2/state/.wake-queue" 2>/dev/null)" "$(printf '\tcheck\t')" "$3 queued nothing in the closed home"
  assert_equals "" "$(find "$1/state/inbox" -type f 2>/dev/null)" "$3 went to the main home's inbox"
  assert_equals "mate relaunch" "$(cat "$1/control.log" 2>/dev/null)" "$3 did not start the stopped session once, at once"
  assert_absent "$1/state/mate.idle-exit" "$3 left the session recorded as stopped"
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    "$ROOT/bin/fm-idle-exit.sh" wake mate --trigger 'the same again' --detach || fail "a second start was not ignored after $3"
  assert_equals "mate relaunch" "$(cat "$1/control.log")" "a second start reached the running session after $3"
  assert_equals "" "$(main_home_tick "$1" "$2")" "the next tick started the session again after $3"
}

# Run last in every Quarterdeck suite: nothing it did may have reached a real CLI
# or server, or written outside its own temp QUARTERDECK_HOME.
require_no_writes_outside_quarterdeck_home() {
  local err qd_files
  if ! err=$(check_no_writes_outside_quarterdeck_home "$QUARTERDECK_HOME" "$GUARD_LOG" \
    "$ATTENTION_AXI_HOME" "$XDG_DATA_HOME" "$HOME" 2>&1); then
    fail "$err"
  fi
  if [ -e "$QUARTERDECK_HOME" ]; then
    qd_files=$(find "$QUARTERDECK_HOME" -mindepth 1 -print 2>/dev/null)
    [ -z "$qd_files" ] || fail "fake-page tests unexpectedly wrote into QUARTERDECK_HOME: $qd_files"
  fi
}
