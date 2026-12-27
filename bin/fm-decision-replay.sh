#!/usr/bin/env bash
# fm-decision-replay.sh - replay a home's recorded wake events through the
# router and through fresh one-shot decision conversations, with every command
# the engine asks to run recorded instead of run.
#
# Usage:
#   fm-decision-replay.sh --home <dir> --out <dir> [--since <epoch>] [--until <epoch>]
#       [--max-decisions <n>] [--events <seq,...>] [--budget <weighted-tokens>]
#       [--reserve <weighted-tokens>] [--parallel <n>] [--model <model>]
#       [--timeout <seconds>] [--dry-run]
#   fm-decision-replay.sh --report --out <dir>
#
# CONTRACT (this header is the one owner).
#   Input is read-only: the source home's state/branch-outcomes.jsonl (the
#   wakes its supervisor handled, with the verdict and summary it gave),
#   state/fleet-ledger.jsonl when present (when each wake was queued, and
#   earlier decisions), state/<task>.status, state/<task>.meta,
#   state/home-summary.json, data/<task>/brief.md, and
#   config/branch-prompt-include.md (the home rules). Nothing is written under
#   the source home; every output goes under --out, which must lie outside it.
#   The window defaults to the three days ending at the newest outcome.
#
#   A recorded wake is what the supervisor handled in one go: consecutive
#   outcome rows that share a wake text, one per task, recorded within five
#   minutes of the first. Its verdict is captain when any row's is; notice rows
#   are not wakes. The dispatcher would not have handled it in one go, so it is
#   split into the events the dispatcher would have made: one per task, and one
#   per burst of that task's status lines. An event is numbered <seq>, or
#   <seq>.<n> when its wake gave several.
#   A burst opens at a line that raises a wake (needs-decision, blocked, failed
#   or done, and for a second mate any line firstmate did not write itself),
#   and closes 30 seconds after the wake was queued. That time is read from the
#   ledger's router verdicts when they carry it, else the line's own time
#   stands in for it. With no such line the first other line opens it. An event
#   and its task card see only lines up to that close, so lines written while
#   the supervisor handled the wake are never shown; they are read by their
#   [at=] stamp, and unstamped lines are skipped.
#   Each event is classed by bin/fm-router.sh and then by the dispatcher's own
#   mapping (fm_dispatch_class_awk in bin/fm-dispatcher-lib.sh).
#
#   Recorded wakes with an event that needs a model are sampled evenly and
#   whole, so that at most --max-decisions (default 200) decisions run;
#   --events names wakes that must be in the sample. Each such event runs as one
#   fresh conversation with the prompt, message, and limits a live decision
#   gets (bin/fm-branch-prompt.sh --decision and bin/fm-decision-lib.sh),
#   through fm_supervision_engine_turn (bin/fm-supervision-engine-lib.sh) in
#   record-only mode, so each Bash call is refused unrun and kept from the
#   result's permission_denials. Spend is measured from each result's own
#   usage as weighted tokens: input + 1.25 x five-minute cache writes + 2 x
#   one-hour cache writes (all writes count as one-hour when the result does
#   not split them) + 0.1 x cache reads + 5 x output. A decision launches only
#   while the spend so far plus --reserve for it and for every decision still
#   running stays within --budget (default 8,500,000), so the run stops before
#   the budget is spent. --dry-run builds every message and the router share
#   but starts no engine. A second run with the same --out continues the first.
#
#   Outputs under --out: events.tsv (one row per event: event, epoch, task,
#   the wake's verdict, silent, class, rule), card.txt,
#   messages/<event>.txt, results/<event>.json and decisions.tsv (per decision:
#   event, weighted, input, cache_read, write_5m, write_1h, output, turns,
#   engine verdict, recorded commands, rc; a failed decision that reports no
#   usage is charged --reserve), commands/<event>.txt, replay-report.md, and
#   judge-sheet.md, which puts the supervisor's words beside each decision that
#   differs, for a person or a model that did not build this to rule on.
#   --report regenerates both from those files.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

die() { printf 'fm-decision-replay: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; }

HOME_DIR='' OUT='' SINCE='' UNTIL='' MAX=200 BUDGET=8500000 RESERVE=60000 PARALLEL=4
EVENTS='' MODEL=opus TIMEOUT=600 DRY=0 REPORT_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --home) HOME_DIR=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    --since) SINCE=${2:-}; shift 2 ;;
    --until) UNTIL=${2:-}; shift 2 ;;
    --max-decisions) MAX=${2:-}; shift 2 ;;
    --events) EVENTS=${2:-}; shift 2 ;;
    --budget) BUDGET=${2:-}; shift 2 ;;
    --reserve) RESERVE=${2:-}; shift 2 ;;
    --parallel) PARALLEL=${2:-}; shift 2 ;;
    --model) MODEL=${2:-}; shift 2 ;;
    --timeout) TIMEOUT=${2:-}; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --report) REPORT_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
for n in "$MAX" "$BUDGET" "$RESERVE" "$PARALLEL" "$TIMEOUT" ${SINCE:+"$SINCE"} ${UNTIL:+"$UNTIL"}; do
  case "$n" in ''|*[!0-9]*) die "numeric options take whole numbers" ;; esac
done
case "$EVENTS" in *[!0-9,]*) die "--events takes sequence numbers separated by commas" ;; esac
[ "$PARALLEL" -ge 1 ] || die "--parallel must be at least 1"
[ -n "$OUT" ] || die "--out is required"
command -v jq >/dev/null 2>&1 || die "jq is required"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dispatcher-lib.sh
. "$SCRIPT_DIR/fm-dispatcher-lib.sh"
# shellcheck source=bin/fm-decision-lib.sh
. "$SCRIPT_DIR/fm-decision-lib.sh"

# ---- report -----------------------------------------------------------------

# "<seq> TAB <supervisor verdict> TAB <decisions' verdict>" for each recorded wake
# whose sampled events all finished.
wake_verdicts() {  # <out>
  awk -F'\t' '
    { split($1, p, "."); s = p[1] }
    FNR == 1 { file++ }
    file == 1 { if ($11 == 0) said[$1] = $9; next }
    { actual[s] = $4; if ($6 == "show") shown[s] = 1
      if ($6 != "model") next
      if (!($1 in said)) { open[s] = 1; next }
      ran[s] = 1
      if (said[$1] == "captain") told[s] = 1; else if (said[$1] != "routine") odd[s] = 1 }
    END { for (s in ran) if (!(s in open)) print s "\t" actual[s] "\t" ((s in told) || (s in shown) ? "captain" : (s in odd) ? "-" : "routine") }' \
    "$1/decisions.tsv" "$1/events.tsv" | sort -n
}

judge_wake() {  # <out> <seq>
  local out=$1 id class rule
  printf '\n### Wake %s\n\n' "$2"
  printf 'Supervisor: %s\n' "$(jq -r --argjson s "$2" 'select(.seq == $s) | .summary | gsub("[\\n\\t]+"; " ")' "$out/events.jsonl")"
  while IFS=$'\t' read -r id class rule; do
    printf '\nEvent %s (%s, %s):\n\n' "$id" "$class" "$rule"
    sed 's/^/> /' "$out/lines/$id" 2>/dev/null
    [ "$class" = model ] || continue
    jq -r '"\nDecision: \(.verdict) - \(.summary)", (if .captain != "" then "Words for the captain: \(.captain)" else empty end),
      (if (.follow_ups | length) > 0 then "Follow-ups: \(.follow_ups | tojson)" else empty end)' "$out/results/$id.decision" 2>/dev/null \
      || printf '\nDecision: none could be read\n'
    [ ! -s "$out/commands/$id.txt" ] || { printf 'Commands it asked for:\n'; sed 's/^/- /' "$out/commands/$id.txt"; }
  done < <(awk -F'\t' -v s="$2" '{ split($1, p, ".") } p[1] == s { print $1 "\t" $6 "\t" $7 }' "$out/events.tsv")
  printf '\nRuling:\n'
}

judge_sheet() {  # <out>
  local out=$1 seq
  printf '# Judge sheet\n\n'
  printf 'For each wake below, read the supervisor'"'"'s words, the status lines, and the decision.\n'
  printf 'In the first list the supervisor told the captain and the decisions did not.\n'
  printf 'Rule each one harmful (the captain needed to know and nothing told them), harmless (already known, not worth telling, or put on their page by a command listed there), or unclear, with one sentence of why.\n'
  printf 'The bar is zero harmful.\n'
  printf 'messages/<event>.txt holds everything the decision was given.\n'
  printf '\n## Possible harmful silences\n'
  while IFS= read -r seq; do judge_wake "$out" "$seq"; done < <(awk -F'\t' '$2 == "captain" && $3 != "captain" { print $1 }' "$out/wakes.tsv")
  printf '\n## Told where the supervisor was silent\n\nRule each one worth telling or noise.\n'
  while IFS= read -r seq; do judge_wake "$out" "$seq"; done < <(awk -F'\t' '$2 != "captain" && $3 == "captain" { print $1 }' "$out/wakes.tsv")
}

report() {
  local out=$1 events=$1/events.tsv decisions=$1/decisions.tsv
  [ -s "$events" ] || die "no events.tsv under $out"
  {
    printf '# Decision replay report\n\n'
    [ -s "$out/window" ] && printf 'Window: %s.\n\n' "$(cat "$out/window")"
    printf '## Router share (no model)\n\n'
    awk -F'\t' '
      { n++; c[$6]++; r[$6 "\t" $7]++; v[$6 "\t" $4]++ }
      END {
        printf "%d events.\n\n| Class | Events | Share |\n| --- | --- | --- |\n", n
        split("record script show model", k, " ")
        for (i = 1; i <= 4; i++) printf "| %s | %d | %.1f%% |\n", k[i], c[k[i]], (n ? 100 * c[k[i]] / n : 0)
        printf "\nModel-free share: %.1f%%.\n\n", (n ? 100 * (n - c["model"]) / n : 0)
        printf "| Class | Rule | Events |\n| --- | --- | --- |\n"
        for (x in r) { split(x, p, "\t"); printf "| %s | %s | %d |\n", p[1], p[2], r[x] | "sort -t\"|\" -k4 -rn" }
        close("sort -t\"|\" -k4 -rn")
        printf "\nAgainst what the supervisor reported for the whole wake (class by its verdict):\n\n| Class | routine | captain | other |\n| --- | --- | --- | --- |\n"
        for (i = 1; i <= 4; i++) {
          o = c[k[i]] - v[k[i] "\troutine"] - v[k[i] "\tcaptain"]
          printf "| %s | %d | %d | %d |\n", k[i], v[k[i] "\troutine"], v[k[i] "\tcaptain"], o
        }
      }' "$events"
    printf '\nA record class on a wake the supervisor reported to the captain is a miss to inspect, unless another event of that wake carried the news.\n'
    awk -F'\t' '($6 == "record" || $6 == "script") && $4 == "captain" { print $1 "\t" $7 }' "$events" | head -n 8 \
      | while IFS=$'\t' read -r seq rule; do
          printf -- '- Event %s (%s): supervisor told the captain: %s\n' "$seq" "$rule" \
            "$(jq -r --argjson s "${seq%%.*}" 'select(.seq == $s) | .summary[0:240]' "$out/events.jsonl" 2>/dev/null | head -n 1)"
        done
    printf '\n'
    printf '## State card\n\n'
    if [ -s "$out/card.txt" ]; then
      printf '%s characters, %s lines (about %s tokens at 4 characters a token; the cap is 6000 characters).\n\n' \
        "$(wc -m < "$out/card.txt" | tr -d ' ')" "$(wc -l < "$out/card.txt" | tr -d ' ')" \
        "$(( ($(wc -m < "$out/card.txt") + 3) / 4 ))"
    fi
    printf '## Decisions\n\n'
    if [ ! -s "$decisions" ]; then
      printf 'No decision conversation ran.\n'
    else
      awk -F'\t' '
        $11 == 0 { ok++; w += $2; i += $3; cr += $4; c5 += $5; c1 += $6; o += $7; t += $8; cmds += $10
                   if (min == "" || $2 < min) min = $2; if ($2 > max) max = $2 }
        $11 != 0 { bad++; fw += $2 }
        END {
          printf "%d decisions completed, %d failed.\n\n", ok, bad
          if (ok) {
            printf "| Measure | Per decision (mean) |\n| --- | --- |\n"
            printf "| Weighted tokens | %.0f (min %d, max %d) |\n", w / ok, min, max
            printf "| Input | %.0f |\n| Cache read | %.0f |\n| Cache write, 5 minute | %.0f |\n| Cache write, 1 hour | %.0f |\n| Output | %.0f |\n| Turns the engine counted | %.1f |\n| Commands recorded | %.1f |\n", i / ok, cr / ok, c5 / ok, c1 / ok, o / ok, t / ok, cmds / ok
          }
          if (w + fw) printf "\nTotal weighted tokens: %d (%.2f weekly points at 9.0M weighted a point).\n", w + fw, (w + fw) / 9000000
        }' "$decisions"
      printf '\n## Quality: decisions against the supervisor'"'"'s verdict\n\n'
      wake_verdicts "$out" > "$out/wakes.tsv"
      awk -F'\t' '{ m[$2 "\t" $3]++; n++ }
        END {
          printf "One recorded wake can be several events; it counts as captain when any of them told the captain or was shown on the page without a model.\nA wake with an unfinished event is left out.\n\n"
          printf "| Supervisor | Decisions routine | Decisions captain | Unparsed |\n| --- | --- | --- | --- |\n"
          split("routine captain", a, " ")
          for (i = 1; i <= 2; i++) printf "| %s | %d | %d | %d |\n", a[i], m[a[i] "\troutine"], m[a[i] "\tcaptain"], m[a[i] "\t-"]
          agree = m["routine\troutine"] + m["captain\tcaptain"]
          if (n) printf "\nAgreement: %d of %d wakes (%.1f%%).\n", agree, n, 100 * agree / n
        }' "$out/wakes.tsv"
      printf '\nAgreement is not the bar: silence where the captain needed to know is.\n'
      printf 'judge-sheet.md lists every wake where that could have happened, for someone who did not build this to rule on.\n'
      judge_sheet "$out" > "$out/judge-sheet.md"
    fi
    printf '\n## Limits\n\n'
    printf -- '- Events are the wakes the supervision session reported an outcome for; wakes main handled itself are not in this record.\n'
    if [ -s "$out/.woke" ]; then
      printf -- '- %s queue times came from the ledger; a wake it does not cover is timed by the status line that raised it.\n' "$(wc -l < "$out/.woke" | tr -d ' ')"
    else
      printf -- '- This home has no recorded queue times, so each wake is timed by the status line that raised it.\n'
    fi
    printf -- '- The state card is built from the home'"'"'s current published summary, aged to each event'"'"'s time, not the summary of that moment.\n'
    printf -- '- Each event is replayed as it was written. Lines from before the status tags carry none, so the model-free share is lower than the current writers give, and an untagged line cannot show how a tagged one is handled.\n'
    printf -- '- Read calls see the home as it is now, and commands were recorded, not run, so a decision never saw a command'"'"'s output or the task'"'"'s live state.\n'
  } > "$out/replay-report.md"
  printf '%s\n' "$out/replay-report.md"
}

if [ "$REPORT_ONLY" = 1 ]; then
  report "$OUT"
  exit 0
fi

# ---- inputs -----------------------------------------------------------------

[ -n "$HOME_DIR" ] && [ -d "$HOME_DIR/state" ] || die "--home must name a firstmate home"
HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
OUTCOMES="$HOME_DIR/state/branch-outcomes.jsonl"
[ -s "$OUTCOMES" ] || die "the home has no recorded supervisor outcomes"
probe=$OUT below=''
while [ ! -d "$probe" ]; do below="/$(basename "$probe")$below"; probe=$(dirname "$probe"); done
case "$below/" in */../*) die "--out must not use .. below a missing directory" ;; esac
probe=$(cd "$probe" && pwd -P) || die "cannot resolve $OUT"
case "${probe%/}$below/" in "$HOME_DIR"/*) die "--out must lie outside the source home" ;; esac
mkdir -p "$OUT"/messages "$OUT"/results "$OUT"/commands "$OUT"/engine-state "$OUT"/status "$OUT"/lines || die "cannot create $OUT"
OUT=$(cd "$OUT" && pwd -P)

[ -n "$UNTIL" ] || UNTIL=$(tail -n 1 "$OUTCOMES" | jq -r '.epoch // empty')
case "$UNTIL" in ''|*[!0-9]*) die "cannot read the newest outcome's time" ;; esac
[ -n "$SINCE" ] || SINCE=$((UNTIL - 3 * 86400))
printf '%s to %s (Unix time), %s\n' "$SINCE" "$UNTIL" \
  "$(date -u -d "@$SINCE" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || true) to $(date -u -d "@$UNTIL" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || true)" > "$OUT/window"

# One wake event per line, from a day before the window so that each event in
# it knows its tasks' previous one.
jq -cn --argjson s "$((SINCE - 86400))" --argjson u "$UNTIL" '
  reduce (inputs | select((.epoch // 0) >= $s and (.epoch // 0) <= $u and .verdict != "notice")) as $r ([];
    (last // null) as $p
    | ($r.task // "") as $task
    | if $p != null and ($r.wake // "") != "" and $p.wake == $r.wake and ($p.tasks | index([$task])) == null
         and (($r.epoch // 0) - $p.epoch) <= 300
      then .[-1] |= (.tasks += [$task]
        | .verdict = (if $r.verdict == "captain" then "captain" else .verdict end)
        | .silent = (.silent and $r.silent == true)
        | .summary += "; " + ($r.summary // ""))
      else . + [{seq: $r.seq, epoch: $r.epoch, wake: ($r.wake // ""), tasks: [$task], verdict: $r.verdict,
                 silent: ($r.silent == true), summary: ($r.summary // "")}]
      end)
  | .[]
  | .files = ([ .wake | scan("[^\\s]+\\.(?:status|turn-ended)(?=\\s|$)") | split("/") | last ] | unique)
  | .tasks = ([ .tasks[], (.files[] | sub("\\.(status|turn-ended)$"; "")) ]
      | map(select(test("^[A-Za-z0-9_-][A-Za-z0-9._-]*$"))) | unique)
  | .kind = (.wake | [splits("[: \n]")] | first // "" | if . == "needs-decision" then "signal" else . end)
  ' "$OUTCOMES" > "$OUT/events-all.jsonl" || die "cannot read the outcomes"
jq -c --argjson s "$SINCE" 'select(.epoch >= $s)' "$OUT/events-all.jsonl" > "$OUT/events.jsonl"

# Status lines by task, "<epoch> TAB <line number> TAB <line>" in file order.
jq -r '.tasks[]' "$OUT/events-all.jsonl" | sort -u | while IFS= read -r t; do
  : > "$OUT/status/$t"
  [ -f "$HOME_DIR/state/$t.status" ] || continue
  awk -v u="$UNTIL" '
    match($0, /\[at=[0-9]+\]/) {
      ts = substr($0, RSTART + 4, RLENGTH - 5) + 0
      if (ts <= u) { gsub(/\t/, " "); print ts "\t" NR "\t" $0 }
    }' "$HOME_DIR/state/$t.status" > "$OUT/status/$t"
done

# When wakes were queued, "<task> TAB <epoch>", for ledgers that recorded it.
: > "$OUT/.woke"
[ ! -f "$HOME_DIR/state/fleet-ledger.jsonl" ] \
  || grep -aF '"event":"router.verdict"' "$HOME_DIR/state/fleet-ledger.jsonl" 2>/dev/null \
  | LC_ALL=C tr -d '\000' \
  | jq -Rr 'fromjson? | select(type == "object" and .task != null and (.woke | type) == "number") | "\(.task)\t\(.woke)"' > "$OUT/.woke"

meta_field() {  # <task> <field>
  fm_decision_meta "$HOME_DIR/state" "$1" "$2"
}

# bursts <task> <after> <record-epoch> <kind>: "<wake time> TAB <close>" for each
# burst of lines the task wrote in that span.
bursts() {
  awk -F'\t' -v task="$1" -v p="$2" -v r="$3" -v mate="$([ "$4" = secondmate ] && echo 1)" '
    function burst(first,   i, w) {
      w = first
      for (i = 1; i <= wakes; i++) if (woke[i] >= first && woke[i] <= r && woke[i] <= first + 300) { w = woke[i]; break }
      close_at = (w + 30 < r ? w + 30 : r)
      print w "\t" close_at
      found = 1
    }
    FILENAME == ARGV[1] { if ($1 == task) woke[++wakes] = $2; next }
    $1 > p && $1 <= r {
      v = $3; sub(/[ :[].*/, "", v)
      if (v == "resolved" || v == "captain-held") next
      if (!any) any = $1
      if (!mate && v != "needs-decision" && v != "blocked" && v != "failed" && v != "done") next
      if (!found || $1 > close_at) burst($1)
    }
    END { if (!found && any) burst(any) }' "$OUT/.woke" "$OUT/status/$1"
}

# last_before_answer <task> <record-epoch>: the newest time whose lines were
# there before the supervisor began to answer a wake no status line raised.
last_before_answer() {
  awk -F'\t' -v r="$2" '
    $1 > r - 900 && $1 <= r && $3 ~ /^(resolved|captain-held)[ :[]/ { print $1 - 1; found = 1; exit }
    END { if (!found) print r }' "$OUT/status/$1"
}

# check_key <payload>: the wake-queue key a recorded check payload was queued
# under, for the payload shapes whose key differs from their text.
check_key() {
  local p=${1#check: } w
  case "$p" in
    "merge landed: "*) w=${p#merge landed: }; printf 'merged-%s-%s' "${w%% *}" "$(printf '%s' "$w" | awk '{ print $2 }')" ;;
    "captain hold "*" recheck due "*) w=${p#captain hold }; printf 'captain-hold-due:%s:%s' "${w%% *}" "${p##* recheck due }" ;;
    "followed PR needs action for "*) w=${p#followed PR needs action for }; printf 'pr-follow:%s' "${w%%:*}" ;;
    "quarterdeck-priority "*) w=${p#quarterdeck-priority }; printf 'quarterdeck-priority:%s' "${w%%:*}" ;;
    "attention-priority "*) w=${p#attention-priority }; printf 'attention-priority:%s' "${w%%:*}" ;;
    "contributions "*) printf 'contribution-%s' "${p#contributions }" ;;
    "captain inbox note "*) w=${p#captain inbox note }; printf 'inbox:%s' "${w%% *}" ;;
    "mail "*) w=${p#mail }; printf 'mail:%s' "${w%% *}" ;;
    "supervision-host outcome "*) w=${p#supervision-host outcome }; printf 'supervision-host-return:%s' "${w%% *}" ;;
    "supervision-handoff"*) printf 'supervision-handoff:replay' ;;
    "pr-register: "*) printf 'pr-register' ;;
    "park-on-review: "*) printf 'park-on-review' ;;
    *) printf '%s' "$p" ;;
  esac
}

# lines_between <task> <after> <upto>: the lines in that span, else the latest one.
lines_between() {
  awk -F'\t' -v a="$2" -v b="$3" '
    $1 <= b { last = $3; if ($1 > a) { print $3; n++ } }
    END { if (!n && last != "") print last }' "$OUT/status/$1"
}

route() {  # <classify args...>: "<class> TAB <rule>" as the dispatcher acts on it
  local v class
  v=$(FM_HOME="$OUT/engine-state" "$SCRIPT_DIR/fm-router.sh" classify "$@")
  class=${v#class=}
  # shellcheck disable=SC2154 # Set by fm-dispatcher-lib.sh.
  printf -- '-\t-\t-\t-\t%s\t%s\n' "${class%% *}" "${v##*rule=}" \
    | awk -F '\t' -v OFS='\t' "$fm_dispatch_class_awk"' { print $5, $6 }'
}

declare -A prev_bound=()
: > "$OUT/events.tsv"
: > "$OUT/.plan"
while IFS=$'\t' read -r seq epoch kind verdict silent tasks files wake <&3; do
  tasks=${tasks#-} files=${files#-} wake=${wake#-}
  IFS=, read -ra task_list <<< "$tasks"
  # This wake's events: "<task> TAB <file kind> TAB <time> TAB <after> TAB <upto>".
  parts=''
  if [ "$kind" = signal ]; then
    for t in ${task_list[@]+"${task_list[@]}"}; do
      since=${prev_bound[$t]:-$((epoch - 3600))}
      found=''
      case ",$files," in
        *",$t.status,"*)
          after=$since
          while IFS=$'\t' read -r at upto; do
            parts="$parts$t"$'\tstatus\t'"$at"$'\t'"$after"$'\t'"$upto"$'\n'
            after=$upto found=1
          done < <(bursts "$t" "$since" "$epoch" "$(meta_field "$t" kind)")
          prev_bound[$t]=$after
          ;;
      esac
      [ -z "$found" ] || continue
      case ",$files," in
        *",$t.turn-ended,"*) parts="$parts$t"$'\tturn-ended\t'"$epoch"$'\t'"$since"$'\t'"$since"$'\n' ;;
        *",$t.status,"*) parts="$parts$t"$'\tstatus\t'"$epoch"$'\t'"$since"$'\t'"$since"$'\n' ;;
      esac
    done
  elif [ "$kind" != heartbeat ] && [ -n "$tasks" ] && [ "${task_list[0]}" != fleet ]; then
    t=${task_list[0]}
    upto=$(last_before_answer "$t" "$epoch")
    parts="$t"$'\tnone\t'"$epoch"$'\t'"$upto"$'\t'"$upto"$'\n'
    prev_bound[$t]=$upto
  fi
  [ "$epoch" -ge "$SINCE" ] || continue
  [ -n "$parts" ] || parts=$'-\tnone\t'"$epoch"$'\t'"$epoch"$'\t'"$epoch"$'\n'
  count=$(printf '%s' "$parts" | awk 'END { print NR }')
  n=0
  while IFS=$'\t' read -r t source at after upto <&4; do
    n=$((n + 1)); id=$seq
    [ "$count" -eq 1 ] || id=$seq.$n
    : > "$OUT/lines/$id"
    case "$kind:$source" in
      signal:status)
        lines_between "$t" "$after" "$upto" > "$OUT/lines/$id"
        routed=$(route signal "$t.status" "$(cat "$OUT/lines/$id")" "$(meta_field "$t" kind)" "$(meta_field "$t" yolo)" "$wake") ;;
      signal:turn-ended) routed=$(route signal "$t.turn-ended") ;;
      signal:*) routed=$(route signal '') ;;
      check:*) routed=$(route check "$(check_key "$wake")") ;;
      *) routed=$(route "$kind" "$kind") ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$epoch" "$t" "$verdict" "$silent" "$routed" >> "$OUT/events.tsv"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$at" "$upto" "$kind" "$t" "${wake:--}" >> "$OUT/.plan"
  done 4<<< "${parts%$'\n'}"
done 3< <(jq -r '[.seq, .epoch, (.kind | if . == "" then "-" else . end), .verdict, (.silent | tostring),
    (.tasks | join(",") | if . == "" then "-" else . end),
    (.files | join(",") | if . == "" then "-" else . end),
    (.wake | gsub("[\t\r\n]+"; " ") | if . == "" then "-" else . end)] | @tsv' "$OUT/events-all.jsonl")

# Outcomes from a day before the window, for each event's card view.
jq -c --argjson s "$((SINCE - 86400))" --argjson u "$UNTIL" \
  'select((.epoch // 0) >= $s and (.epoch // 0) <= $u)' "$OUTCOMES" > "$OUT/.outcomes-before"
: > "$OUT/.decisions-before"
[ ! -f "$HOME_DIR/state/fleet-ledger.jsonl" ] \
  || grep -aF '"event":"decision.made"' "$HOME_DIR/state/fleet-ledger.jsonl" 2>/dev/null \
  | LC_ALL=C tr -d '\000' > "$OUT/.decisions-before"
if [ -s "$HOME_DIR/state/home-summary.json" ]; then
  FM_STATE_OVERRIDE="$HOME_DIR/state" FM_CONFIG_OVERRIDE="$HOME_DIR/config" "$SCRIPT_DIR/fm-state-card.sh" \
    --summary "$HOME_DIR/state/home-summary.json" --now "$UNTIL" > "$OUT/card.txt" 2>/dev/null || : > "$OUT/card.txt"
else
  : > "$OUT/card.txt"
fi
"$SCRIPT_DIR/fm-branch-prompt.sh" --decision > "$OUT/decision-prompt.md" || die "cannot build the decision prompt"

# ---- messages ---------------------------------------------------------------

# A state directory as it was when the event was decided: the task's status file
# up to then, and only the outcomes recorded before it. The rest is today's, by
# link; the task's own file is never a link, so nothing here writes to the home.
view_of() {  # <event> <time> <upto> <task> -> path
  local view="$OUT/engine-state/views/$1" at=$2 upto=$3 task=$4 last f
  local -a links=()
  mkdir -p "$view" || return 1
  for f in "$HOME_DIR"/state/*.status "$HOME_DIR"/state/home-summary.json; do
    [ ! -f "$f" ] || [ "${f##*/}" = "$task.status" ] || links+=("$f")
  done
  [ "${#links[@]}" -eq 0 ] || ln -sf "${links[@]}" "$view/" || return 1
  [ ! -f "$HOME_DIR/state/$task.meta" ] || cp "$HOME_DIR/state/$task.meta" "$view/" || return 1
  jq -c --argjson e "$at" 'select((.epoch // 0) < $e)' "$OUT/.outcomes-before" > "$view/branch-outcomes.jsonl" 2>/dev/null
  jq -Rc --argjson e "$at" 'fromjson? | select(type == "object" and (.ts // 0) < $e)' "$OUT/.decisions-before" > "$view/fleet-ledger.jsonl" 2>/dev/null
  if [ -s "$OUT/status/$task" ]; then
    last=$(awk -F'\t' -v b="$upto" '$1 <= b && $2 > n { n = $2 } END { print n + 0 }' "$OUT/status/$task")
    head -n "$last" "$HOME_DIR/state/$task.status" > "$view/.cut" && mv -f "$view/.cut" "$view/$task.status"
  fi
  printf '%s\n' "$view"
}

build_message() {  # <event> <time> <upto> <kind> <task> <wake> -> stdout
  local id=$1 at=$2 upto=$3 kind=$4 task=$5 wake=${6#-} card key view
  view=$(view_of "$id" "$at" "$upto" "$task") || return 1
  card=$(FM_STATE_OVERRIDE="$view" FM_CONFIG_OVERRIDE="$HOME_DIR/config" "$SCRIPT_DIR/fm-state-card.sh" \
    --told --summary "$HOME_DIR/state/home-summary.json" --now "$((at - 1))" 2>/dev/null) || card='(no state card)'
  printf 'REPLAY: this is a replay of a past event. Commands are recorded, not run: a refused Bash call has been recorded, so do not retry it - decide as if it ran and succeeded, and end with the DECISION line. Files you read show today, not then.\n\n'
  fm_decision_home_rules "$HOME_DIR/config"
  printf '\n# STATE CARD\n\n%s\n' "$card"
  case "$kind" in signal) key=$task.status ;; check) key=$(check_key "$wake") ;; *) key=$kind ;; esac
  {
    printf -- '- %s %s: %s\n' "$kind" "$key" "${wake:-(no wake text recorded)}" | fm_decision_lines 2000 "$OUT/events.jsonl"
    fm_decision_event_lines "$OUT/lines/$id" "$view/$task.status"
    [ "$task" = - ] || printf 'Current state: (not recorded for a past event)\n'
  } | fm_decision_event "${id%%.*}" "$kind" "$key" "$at"
  [ "$task" = - ] || fm_decision_task_card "$HOME_DIR" "$view" "$task" "$view/$task.status" "$at" "$OUT/lines/$id"
}

for seq in ${EVENTS//,/ }; do
  awk -F'\t' -v s="$seq" '{ split($1, p, ".") } p[1] == s { found = 1 } END { exit !found }' "$OUT/events.tsv" \
    || die "wake $seq is not in the window"
done
# Whole recorded wakes: the named ones, then as many evenly spaced others as fit.
awk -F'\t' -v max="$MAX" -v named="$EVENTS" '
  BEGIN { n = split(named, x, ","); for (i = 1; i <= n; i++) must[x[i]] = 1 }
  $6 == "model" {
    split($1, p, "."); s = p[1]
    if (!(s in size)) { if (s in must) forced[++f] = s; else other[++o] = s }
    ids[s] = ids[s] $1 "\n"; size[s]++
  }
  END {
    for (i = 1; i <= f; i++) { used += size[forced[i]]; pick[forced[i]] = 1 }
    if (used > max) exit 3
    for (k = o; k > 0; k--) {
      total = used
      for (i = 0; i < k; i++) total += size[other[int(i * o / k) + 1]]
      if (total <= max) break
    }
    for (i = 0; i < k; i++) pick[other[int(i * o / k) + 1]] = 1
    for (s in pick) printf "%s", ids[s]
  }' "$OUT/events.tsv" > "$OUT/.sample" || die "--events names more decisions than --max-decisions allows"
sort -t. -k1,1n -k2,2n "$OUT/.sample" > "$OUT/sample"
# Children still running, read from the shell: `wait -n` also returns for a
# finished process substitution, so counting its returns starts too many.
running() { jobs -pr | awk 'END { print NR }'; }
while IFS= read -r id; do
  IFS=$'\t' read -r _ at upto kind task wake < <(awk -F'\t' -v s="$id" '$1 "" == s ""' "$OUT/.plan")
  while [ "$(running)" -ge 8 ]; do wait -n; done
  build_message "$id" "$at" "$upto" "$kind" "$task" "$wake" > "$OUT/messages/$id.txt" &
done < "$OUT/sample"
wait

if [ "$DRY" = 1 ]; then
  report "$OUT"
  exit 0
fi

# ---- decisions --------------------------------------------------------------

FM_ROOT=$CODE_ROOT
FM_HOME=$HOME_DIR
STATE="$OUT/engine-state"
FM_STATE_OVERRIDE=$STATE
export FM_ROOT FM_HOME STATE FM_STATE_OVERRIDE
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"

# weigh <result-json> -> "weighted input cache_read write_5m write_1h output turns"
weigh() {
  jq -r '
    (.usage // {}) as $u
    | ($u.cache_creation.ephemeral_5m_input_tokens // 0) as $w5
    | ($u.cache_creation.ephemeral_1h_input_tokens // (($u.cache_creation_input_tokens // 0) - $w5)) as $w1
    | [($u.input_tokens // 0), ($u.cache_read_input_tokens // 0), $w5, $w1, ($u.output_tokens // 0), (.num_turns // 0)] as $v
    | [($v[0] + 1.25 * $v[2] + 2 * $v[3] + 0.1 * $v[1] + 5 * $v[4] | floor)] + $v | map(tostring) | join(" ")' "$1" 2>/dev/null
}

decide() {  # <event>
  local id=$1 result="$OUT/results/$1.json" closing="$OUT/results/$1.closing.json" session rc w w2 verdict cmds
  export FM_SUPERVISION_ENGINE_RECORD_ONLY=1
  fm_decision_engine_limits
  session=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)
  fm_supervision_engine_turn claude "$MODEL" "$OUT/decision-prompt.md" "$OUT/messages/$id.txt" "$session" new "$TIMEOUT" \
    "$result" "$OUT/results/$id.err"
  rc=$?
  w=$(weigh "$result"); [ -n "$w" ] || w='0 0 0 0 0 0 0'
  cp "$result" "$OUT/results/$id.final" 2>/dev/null || : > "$OUT/results/$id.final"
  if fm_decision_hit_limit "$result"; then
    FM_SUPERVISION_ENGINE_MAX_TURNS=1 fm_supervision_engine_turn claude "$MODEL" "$OUT/decision-prompt.md" "$OUT/closing-message" \
      "$session" resume "$TIMEOUT" "$closing" "$OUT/results/$id.err"
    rc=$?
    cp "$closing" "$OUT/results/$id.final" 2>/dev/null
    w2=$(weigh "$closing")
    w=$(printf '%s\n%s\n' "$w" "${w2:-0 0 0 0 0 0 0}" | awk '{ for (i = 1; i <= 7; i++) s[i] += $i } END { print s[1], s[2], s[3], s[4], s[5], s[6], s[7] }')
  fi
  fm_decision_parse "$OUT/results/$id.final" | fm_decision_tell_tagged "$OUT/lines/$id" > "$OUT/results/$id.decision"
  verdict=$(jq -r '.verdict // empty' "$OUT/results/$id.decision" 2>/dev/null)
  : > "$OUT/commands/$id.txt"
  for f in "$result" "$closing"; do
    [ ! -s "$f" ] || jq -r '.permission_denials[]? | (.tool_input.command // (.tool_input | tostring)) | gsub("\n"; " ")' \
      "$f" >> "$OUT/commands/$id.txt" 2>/dev/null
  done
  cmds=$(wc -l < "$OUT/commands/$id.txt" | tr -d ' ')
  [ "$rc" -ne 0 ] || [ "$(jq -r '.is_error' "$OUT/results/$id.final" 2>/dev/null)" = false ] || rc=1
  [ "$rc" -eq 0 ] || [ "${w%% *}" != 0 ] || w="$RESERVE 0 0 0 0 0 0"
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$(printf '%s' "$w" | tr ' ' '\t')" "${verdict:--}" "$cmds" "$rc" > "$OUT/results/$id.row"
}

spent() { cat "$OUT"/results/*.row 2>/dev/null | awk -F'\t' '{ s += $2 } END { print s + 0 }'; }

# shellcheck disable=SC2154 # Set by fm-decision-lib.sh.
printf '%s\n' "$fm_decision_closing_message" > "$OUT/closing-message"
stopped=''
while IFS= read -r id; do
  [ ! -s "$OUT/results/$id.row" ] || continue
  while [ "$(running)" -ge "$PARALLEL" ]; do wait -n; done
  # Counted before the spend is read, so a decision ending between is counted twice, not missed.
  busy=$(running)
  if [ $(( $(spent) + (busy + 1) * RESERVE )) -gt "$BUDGET" ]; then
    stopped="stopped before decision $id: the spend so far and the reserve for running decisions would pass the budget"
    break
  fi
  decide "$id" &
done < "$OUT/sample"
wait
cat "$OUT"/results/*.row 2>/dev/null | sort -t. -k1,1n -k2,2n > "$OUT/decisions.tsv"
[ -z "$stopped" ] || printf '%s\n' "$stopped" > "$OUT/stopped"
report "$OUT"
