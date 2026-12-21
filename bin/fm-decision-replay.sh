#!/usr/bin/env bash
# fm-decision-replay.sh - replay a home's recorded wake events through the
# log-only router and through fresh one-shot decision conversations, with
# every command the engine asks to run recorded instead of run.
#
# Usage:
#   fm-decision-replay.sh --home <dir> --out <dir> [--since <epoch>] [--until <epoch>]
#       [--max-decisions <n>] [--budget <weighted-tokens>] [--reserve <weighted-tokens>]
#       [--parallel <n>] [--model <model>] [--timeout <seconds>] [--dry-run]
#   fm-decision-replay.sh --report --out <dir>
#
# CONTRACT (this header is the one owner).
#   Input is read-only: the source home's state/branch-outcomes.jsonl (the
#   wakes its supervisor handled, with the verdict and summary it gave),
#   state/<task>.status (for the status lines each event carried),
#   state/home-summary.json (for the state card),
#   state/<task>.meta (task kind and merge posture), data/<task>/brief.md
#   (named on the task card), and
#   config/branch-prompt-include.md (the home rules). Nothing is written under
#   the source home; every output goes under --out, which must lie outside it.
#   The window defaults to the three days ending at the newest outcome.
#
#   An event is one recorded wake: consecutive outcome rows that share a wake
#   text, one per task, recorded within five minutes of the first, are one
#   event, its verdict captain when any row's is; notice rows are not wakes.
#   Each event is classed by bin/fm-router.sh under its recorded wake kind
#   (signal, stale, check, heartbeat; anything else is unknown), a signal by
#   every status file it names and the most severe verdict, a check by the
#   queue key its payload shape was queued under; the router share counts
#   events and needs no model.
#   The record holds no wake time, so it is estimated per event: 30 seconds
#   after the first status line of its tasks since their previous outcome that
#   firstmate did not write itself (resolved, captain-held), and never after the
#   outcome's own time. With no such line no status line newer than the
#   previous outcome is used. An event's status lines, and its task card, see
#   only lines up to that bound, so lines written while the supervisor handled
#   the wake are never shown; they are read by their [at=] stamp, and unstamped
#   lines are skipped.
#   Events the router classes as needing a model are then sampled evenly, up
#   to --max-decisions (default 200), and each runs as one fresh decision
#   conversation: the bin/fm-branch-prompt.sh --decision prompt, and a first
#   message holding the home rules, the state card (bin/fm-state-card.sh), the
#   event, and a task card per task (title, brief path, the newest 8 open
#   questions with a count of any left off, and the last 5 status lines). The
#   turn runs through
#   fm_supervision_engine_turn (bin/fm-supervision-engine-lib.sh) in
#   record-only mode, so each Bash call is refused unrun and kept from the
#   result's permission_denials. Spend is measured from each result's own
#   usage as weighted tokens: input + 1.25 x five-minute cache writes + 2 x
#   one-hour cache writes (all writes count as one-hour when the result does
#   not split them) + 0.1 x cache reads + 5 x output. A decision launches only
#   while the spend so far plus --reserve for it and for every decision still
#   running stays within --budget (default 8,500,000), so the run stops before
#   the budget is spent. --dry-run builds every message and the router share
#   but starts no engine.
#
#   Outputs under --out: events.tsv (one row per event: seq, epoch, tasks,
#   actual verdict, silent, router class, router rule), card.txt,
#   messages/<seq>.txt, results/<seq>.json and decisions.tsv (per decision:
#   seq, weighted, input, cache_read, write_5m, write_1h, output, turns,
#   engine verdict, recorded commands, rc; a failed decision that reports no
#   usage is charged --reserve), commands/<seq>.txt, and
#   replay-report.md, which --report regenerates from those files.
#   The card each decision sees is today's published summary aged to the
#   event's estimated time, with last decisions taken only from outcomes
#   recorded before it; Read calls see the home as it is now. The report says so.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

die() { printf 'fm-decision-replay: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; }

HOME_DIR='' OUT='' SINCE='' UNTIL='' MAX=200 BUDGET=8500000 RESERVE=60000 PARALLEL=4
MODEL=opus TIMEOUT=600 DRY=0 REPORT_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --home) HOME_DIR=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    --since) SINCE=${2:-}; shift 2 ;;
    --until) UNTIL=${2:-}; shift 2 ;;
    --max-decisions) MAX=${2:-}; shift 2 ;;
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
[ "$PARALLEL" -ge 1 ] || die "--parallel must be at least 1"
[ -n "$OUT" ] || die "--out is required"
command -v jq >/dev/null 2>&1 || die "jq is required"

# ---- report -----------------------------------------------------------------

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
        printf "\nAgainst what the supervisor actually reported (router class by actual verdict):\n\n| Class | routine | captain | other |\n| --- | --- | --- | --- |\n"
        for (i = 1; i <= 4; i++) {
          o = c[k[i]] - v[k[i] "\troutine"] - v[k[i] "\tcaptain"]
          printf "| %s | %d | %d | %d |\n", k[i], v[k[i] "\troutine"], v[k[i] "\tcaptain"], o
        }
      }' "$events"
    printf '\nA record or script class on an event the supervisor reported to the captain is a router miss to inspect.\n'
    awk -F'\t' '($6 == "record" || $6 == "script") && $4 == "captain" { print $1 "\t" $7 }' "$events" | head -n 8 \
      | while IFS=$'\t' read -r seq rule; do
          printf -- '- Event %s (%s): supervisor told the captain: %s\n' "$seq" "$rule" \
            "$(jq -r --argjson s "$seq" 'select(.seq == $s) | .summary[0:240]' "$out/events.jsonl" 2>/dev/null | head -n 1)"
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
            printf "| Input | %.0f |\n| Cache read | %.0f |\n| Cache write, 5 minute | %.0f |\n| Cache write, 1 hour | %.0f |\n| Output | %.0f |\n| Model calls | %.1f |\n| Commands recorded | %.1f |\n", i / ok, cr / ok, c5 / ok, c1 / ok, o / ok, t / ok, cmds / ok
          }
          if (w + fw) printf "\nTotal weighted tokens: %d (%.2f weekly points at 9.0M weighted a point).\n", w + fw, (w + fw) / 9000000
        }' "$decisions"
      printf '\n## Quality: decision verdict against the supervisor'"'"'s verdict\n\n'
      awk -F'\t' 'NR == FNR { actual[$1] = $4; next } $11 == 0 { m[actual[$1] "\t" $9]++; n++ }
        END {
          printf "| Supervisor | Decision routine | Decision captain | Decision unparsed |\n| --- | --- | --- | --- |\n"
          split("routine captain", a, " ")
          for (i = 1; i <= 2; i++) printf "| %s | %d | %d | %d |\n", a[i], m[a[i] "\troutine"], m[a[i] "\tcaptain"], m[a[i] "\t-"]
          agree = m["routine\troutine"] + m["captain\tcaptain"]
          if (n) printf "\nAgreement: %d of %d (%.1f%%).\n", agree, n, 100 * agree / n
        }' "$events" "$decisions"
      printf '\n### Examples\n\n'
      local seq actual dverdict ssum dsum shown=0 kind
      for kind in disagree agree; do
        while IFS=$'\t' read -r seq actual dverdict; do
          [ "$shown" -lt 12 ] || break
          ssum=$(jq -r --argjson s "$seq" 'select(.seq == $s) | .summary' "$out/events.jsonl" 2>/dev/null | head -n 1)
          dsum=$(sed -n 's/^DECISION //p' "$out/results/$seq.decision" 2>/dev/null | jq -r '.summary // empty' 2>/dev/null)
          printf -- '- Event %s (%s): supervisor %s - %s\n  Decision %s - %s\n' "$seq" "$kind" "$actual" "${ssum:0:300}" "$dverdict" "${dsum:0:300}"
          if [ -s "$out/commands/$seq.txt" ]; then
            printf '  Commands it would have run: %s\n' "$(head -c 300 "$out/commands/$seq.txt" | tr '\n' ';')"
          fi
          shown=$((shown + 1))
        done < <(awk -F'\t' -v want="$kind" 'NR == FNR { actual[$1] = $4; next }
          $11 == 0 && ((want == "disagree") == (actual[$1] != $9)) { print $1 "\t" actual[$1] "\t" $9 }' \
          "$events" "$decisions" | head -n 8)
      done
    fi
    printf '\n## Limits\n\n'
    printf -- '- Events are the wakes the supervision session reported an outcome for; wakes main handled itself are not in this record.\n'
    printf -- '- Wake times are not recorded, so each is estimated from the status lines; a replayed event may see fewer lines than the supervisor did.\n'
    printf -- '- The state card is built from the home'"'"'s current published summary, aged to each event'"'"'s time, not the summary of that moment.\n'
    printf -- '- Read calls see the home as it is now, and commands were recorded, not run, so a decision never saw a command'"'"'s output.\n'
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

# Status lines by task, "<epoch> TAB <line>" in file order.
jq -r '.tasks[]' "$OUT/events-all.jsonl" | sort -u | while IFS= read -r t; do
  : > "$OUT/status/$t"
  [ -f "$HOME_DIR/state/$t.status" ] || continue
  awk -v u="$UNTIL" '
    match($0, /\[at=[0-9]+\]/) {
      ts = substr($0, RSTART + 4, RLENGTH - 5) + 0
      if (ts <= u) { gsub(/\t/, " "); print ts "\t" $0 }
    }' "$HOME_DIR/state/$t.status" > "$OUT/status/$t"
done

meta_field() {  # <task> <field>
  local meta="$HOME_DIR/state/$1.meta"
  case "$1" in ''|*/*|.*) return 0 ;; esac
  [ -f "$meta" ] && sed -n "s/^$2=//p" "$meta" | head -n 1
}

# trigger <task> <after> <record-epoch>: the time of the line that raised the
# wake - the first line in that span with a wake-raising verb, else the first
# one that firstmate itself did not write.
trigger() {
  awk -F'\t' -v p="$2" -v r="$3" '
    $1 > p && $1 <= r {
      v = $2; sub(/[ :[].*/, "", v)
      if (v == "needs-decision" || v == "blocked" || v == "failed" || v == "done") { print $1; found = 1; exit }
      if (!any && v != "resolved" && v != "captain-held") { any = $1 }
    }
    END { if (!found && any != "") print any }' "$OUT/status/$1"
}

# check_key <payload>: the wake-queue key a recorded check payload was queued
# under, for the payload shapes whose key differs from their text.
check_key() {
  local p=${1#check: } w
  case "$p" in
    "merge landed: "*) w=${p#merge landed: }; printf 'merged-%s-%s' "${w%% *}" "$(printf '%s' "$w" | awk '{ print $2 }')" ;;
    "captain hold "*" recheck due "*) w=${p#captain hold }; printf 'captain-hold-due:%s:%s' "${w%% *}" "${p##* recheck due }" ;;
    "followed PR needs action for "*) w=${p#followed PR needs action for }; printf 'pr-follow:%s' "${w%%:*}" ;;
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
    $1 <= b { last = $2; if ($1 > a) { print $2; n++ } }
    END { if (!n && last != "") print last }' "$OUT/status/$1"
}

route() {  # <classify args...>
  FM_HOME="$OUT/engine-state" "$SCRIPT_DIR/fm-router.sh" classify "$@"
}

severity() {  # <verdict-line>
  case "$1" in "class=model "*) echo 4 ;; "class=show "*) echo 3 ;; "class=script "*) echo 2 ;; "class=record "*) echo 1 ;; *) echo 0 ;; esac
}

declare -A prev_record=() prev_bound=()
: > "$OUT/events.tsv"
: > "$OUT/.plan"
while IFS=$'\t' read -r seq epoch kind verdict silent tasks files wake <&3; do
  tasks=${tasks#-} files=${files#-} wake=${wake#-}
  IFS=, read -ra task_list <<< "$tasks"
  IFS=, read -ra file_list <<< "$files"
  bound=0
  for t in ${task_list[@]+"${task_list[@]}"}; do
    before=${prev_record[$t]:-$((epoch - 3600))}
    at=$(trigger "$t" "$before" "$epoch")
    if [ -n "$at" ]; then
      at=$((at + 30))
      [ "$at" -le "$epoch" ] || at=$epoch
    else
      at=$before
    fi
    [ "$at" -le "$bound" ] || bound=$at
  done
  [ "${#task_list[@]}" -gt 0 ] || bound=$epoch
  at=$bound
  : > "$OUT/lines/$seq"
  verdict_line=''
  for t in ${task_list[@]+"${task_list[@]}"}; do
    since=${prev_bound[$t]:-${prev_record[$t]:-$((epoch - 3600))}}
    prev_record[$t]=$epoch prev_bound[$t]=$bound
    [ "$epoch" -ge "$SINCE" ] || continue
    [ "$kind" = signal ] || continue
    case ",$files," in *",$t.status,"*) lines_between "$t" "$since" "$bound" >> "$OUT/lines/$seq" ;; esac
    task_kind=$(meta_field "$t" kind); yolo=$(meta_field "$t" yolo)
    for f in ${file_list[@]+"${file_list[@]}"}; do
      case "$f" in
        "$t.status") v=$(route signal "$f" "$(lines_between "$t" "$since" "$bound")" "${task_kind:-ship}" "$yolo" "$wake") ;;
        "$t.turn-ended") v=$(route signal "$f") ;;
        *) continue ;;
      esac
      [ "$(severity "$v")" -lt "$(severity "$verdict_line")" ] || verdict_line=$v
    done
  done
  [ "$epoch" -ge "$SINCE" ] || continue
  if [ -z "$verdict_line" ]; then
    case "$kind" in
      signal) verdict_line=$(route signal '') ;;
      check) verdict_line=$(route check "$(check_key "$wake")") ;;
      *) verdict_line=$(route "$kind" "$kind") ;;
    esac
  fi
  class=${verdict_line#class=}; class=${class%% *}
  rule=${verdict_line##*rule=}
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$seq" "$epoch" "${tasks:--}" "$verdict" "$silent" "$class" "$rule" >> "$OUT/events.tsv"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$seq" "$at" "$bound" "$kind" "${tasks:--}" "${files:--}" "${wake:--}" >> "$OUT/.plan"
done 3< <(jq -r '[.seq, .epoch, (.kind | if . == "" then "-" else . end), .verdict, (.silent | tostring),
    (.tasks | join(",") | if . == "" then "-" else . end),
    (.files | join(",") | if . == "" then "-" else . end),
    (.wake | gsub("[\t\r\n]+"; " ") | if . == "" then "-" else . end)] | @tsv' "$OUT/events-all.jsonl")

# Outcomes from a day before the window, for each event's card view.
jq -c --argjson s "$((SINCE - 86400))" --argjson u "$UNTIL" \
  'select((.epoch // 0) >= $s and (.epoch // 0) <= $u)' "$OUTCOMES" > "$OUT/.outcomes-before"
if [ -s "$HOME_DIR/state/home-summary.json" ]; then
  FM_STATE_OVERRIDE="$HOME_DIR/state" FM_CONFIG_OVERRIDE="$HOME_DIR/config" "$SCRIPT_DIR/fm-state-card.sh" \
    --summary "$HOME_DIR/state/home-summary.json" --now "$UNTIL" > "$OUT/card.txt" 2>/dev/null || : > "$OUT/card.txt"
else
  : > "$OUT/card.txt"
fi
"$SCRIPT_DIR/fm-branch-prompt.sh" --decision > "$OUT/decision-prompt.md" || die "cannot build the decision prompt"

# ---- messages ---------------------------------------------------------------

# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"

task_card() {  # <task> <upto>
  local task=$1 upto=$2 kind project pr title open n
  kind=$(meta_field "$task" kind); project=$(meta_field "$task" project); pr=$(meta_field "$task" pr)
  printf '\n# TASK CARD\n\ntask=%s kind=%s project=%s pr=%s\n' "$task" "${kind:-unknown}" "${project:-unknown}" "${pr:-none}"
  title=$(jq -r --arg id "$task" '[(.queued // [])[], (.active_children // [])[] | select(.id == $id) | .title // .name // empty] | first // empty' \
    "$HOME_DIR/state/home-summary.json" 2>/dev/null)
  [ -z "$title" ] || printf 'title=%s\n' "$title"
  [ ! -f "$HOME_DIR/data/$task/brief.md" ] || printf 'brief=%s\n' "$HOME_DIR/data/$task/brief.md"
  awk -F'\t' -v b="$upto" '$1 <= b { print $2 }' "$OUT/status/$task" > "$OUT/.upto"
  open=$(status_open_decisions "$OUT/.upto" "${kind:-ship}")
  printf 'Open questions:\n'
  if [ -z "$open" ]; then
    printf -- '- none\n'
  else
    printf '%s\n' "$open" | tail -n 8 | awk -F'\t' '{ print "- [" $1 "] " $2 ": " $3 }' | cut -c1-240
    n=$(printf '%s\n' "$open" | awk 'END { print NR }')
    [ "$n" -le 8 ] || printf -- '- (%s older open questions left off)\n' "$((n - 8))"
  fi
  printf 'Recent status lines, oldest first:\n'
  tail -n 5 "$OUT/.upto" | cut -c1-400 | sed 's/^/- /'
}

build_message() {  # <seq> <time> <upto> <kind> <tasks> <files> <wake> -> stdout
  local seq=$1 at=$2 upto=$3 kind=$4 tasks=${5#-} files=${6#-} wake=${7#-} card key t view="$OUT/card-views/$1"
  local -a task_list
  # The card's last decisions come only from outcomes recorded before the event.
  mkdir -p "$view"
  ln -sf "$HOME_DIR/state/"*.status "$view/" 2>/dev/null
  jq -c --argjson e "$at" 'select((.epoch // 0) < $e)' "$OUT/.outcomes-before" 2>/dev/null | tail -n 50 > "$view/branch-outcomes.jsonl"
  card=$(FM_STATE_OVERRIDE="$view" FM_CONFIG_OVERRIDE="$HOME_DIR/config" "$SCRIPT_DIR/fm-state-card.sh" \
    --summary "$HOME_DIR/state/home-summary.json" --now "$at" 2>/dev/null) || card='(no state card)'
  printf 'REPLAY: this is a replay of a past event. Commands are recorded, not run: a refused Bash call has been recorded, so do not retry it - decide as if it ran, and end with the DECISION line.\n\n'
  printf '# HOME RULES\n\n'
  if [ -s "$HOME_DIR/config/branch-prompt-include.md" ]; then cat "$HOME_DIR/config/branch-prompt-include.md"; else printf '(none)\n'; fi
  printf '\n# STATE CARD\n\n%s\n\n' "$card"
  key=$kind
  [ "$kind" != signal ] || key=${files//,/ }
  printf '# EVENT\n\nseq=%s kind=%s key=%s time=%s\n' "$seq" "$kind" "$key" \
    "$(date -u -d "@$at" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' "$at")"
  if [ "$kind" != signal ]; then
    printf '%s\n' "${wake:-(no wake text recorded)}"
  elif [ -s "$OUT/lines/$seq" ]; then
    cut -c1-400 "$OUT/lines/$seq"
  else
    printf '(no status line recorded)\n'
  fi
  IFS=, read -ra task_list <<< "$tasks"
  for t in ${task_list[@]+"${task_list[@]}"}; do task_card "$t" "$upto"; done
}

awk -F'\t' '$6 == "model" { print $1 }' "$OUT/events.tsv" > "$OUT/.model-seqs"
total=$(wc -l < "$OUT/.model-seqs" | tr -d ' ')
# An even sample across the window, at most MAX.
if [ "$total" -le "$MAX" ]; then
  cp "$OUT/.model-seqs" "$OUT/sample"
else
  awk -v n="$total" -v m="$MAX" '{ a[NR] = $1 } END { for (i = 0; i < m; i++) print a[int(i * n / m) + 1] }' \
    "$OUT/.model-seqs" > "$OUT/sample"
fi
while IFS= read -r seq; do
  IFS=$'\t' read -r _ at upto kind tasks files wake < <(awk -F'\t' -v s="$seq" '$1 == s' "$OUT/.plan")
  build_message "$seq" "$at" "$upto" "$kind" "$tasks" "$files" "$wake" > "$OUT/messages/$seq.txt"
done < "$OUT/sample"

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

decide() {  # <seq>
  local seq=$1 result="$OUT/results/$1.json" rc w verdict cmds
  FM_SUPERVISION_ENGINE_RECORD_ONLY=1 fm_supervision_engine_turn claude "$MODEL" "$OUT/decision-prompt.md" \
    "$OUT/messages/$seq.txt" "$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)" new "$TIMEOUT" \
    "$result" "$OUT/results/$seq.err"
  rc=$?
  w=$(weigh "$result"); [ -n "$w" ] || w='0 0 0 0 0 0 0'
  jq -r '.result // ""' "$result" 2>/dev/null | grep '^DECISION ' | tail -n 1 > "$OUT/results/$seq.decision"
  verdict=$(sed -n 's/^DECISION //p' "$OUT/results/$seq.decision" | jq -r '.verdict // empty' 2>/dev/null)
  case "$verdict" in routine|captain) ;; *) verdict=- ;; esac
  jq -r '.permission_denials[]? | (.tool_input.command // (.tool_input | tostring)) | gsub("\n"; " ")' \
    "$result" > "$OUT/commands/$seq.txt" 2>/dev/null || : > "$OUT/commands/$seq.txt"
  cmds=$(wc -l < "$OUT/commands/$seq.txt" | tr -d ' ')
  [ "$rc" -ne 0 ] || [ "$(jq -r '.is_error' "$result" 2>/dev/null)" = false ] || rc=1
  [ "$rc" -eq 0 ] || [ "${w%% *}" != 0 ] || w="$RESERVE 0 0 0 0 0 0"
  printf '%s\t%s\t%s\t%s\t%s\n' "$seq" "$(printf '%s' "$w" | tr ' ' '\t')" "$verdict" "$cmds" "$rc" > "$OUT/results/$seq.row"
}

spent() { cat "$OUT"/results/*.row 2>/dev/null | awk -F'\t' '{ s += $2 } END { print s + 0 }'; }

running=0 launched=0 stopped=''
while IFS= read -r seq; do
  [ ! -s "$OUT/results/$seq.row" ] || continue
  while [ "$running" -ge "$PARALLEL" ]; do wait -n; running=$((running - 1)); done
  if [ $(( $(spent) + (running + 1) * RESERVE )) -gt "$BUDGET" ]; then
    stopped="stopped before decision $seq: the spend so far and the reserve for running decisions would pass the budget"
    break
  fi
  decide "$seq" &
  running=$((running + 1)) launched=$((launched + 1))
done < "$OUT/sample"
wait
cat "$OUT"/results/*.row 2>/dev/null | sort -n > "$OUT/decisions.tsv"
[ -z "$stopped" ] || printf '%s\n' "$stopped" > "$OUT/stopped"
report "$OUT"
