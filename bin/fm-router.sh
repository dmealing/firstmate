#!/usr/bin/env bash
# fm-router.sh - the model-free wake router.
#
# Usage:
#   fm-router.sh classify <kind> <key> [<status-lines> [<task-kind> [<yolo> [<payload>]]]]
#   fm-router.sh log-queue
#   fm-router.sh list-queue
#
# CONTRACT (this header is the one owner of the rule table).
#   The router classes every wake event into exactly one of:
#     record  update records only; no one needs to look
#     script  a firstmate script handles it with no model
#     show    publish it for the captain (Quarterdeck) with no model
#     model   a model decision is needed
#   and names the rule that decided it. Unknown always means model: an event
#   the table does not name is never dropped or downgraded.
#   It only classes: bin/fm-dispatcher.sh acts on the verdicts in a home that
#   runs it, and everywhere else nothing a supervisor does depends on them.
#
#   Rule table (first match wins):
#     heartbeat                                   model   heartbeat-review
#     stale                                       script  stale-peek
#     check inbox:* | mail*                       model   captain-message
#     check contribution-*                        model   contribution-signal
#     check merged-*                              script  merged-refresh
#     check pr-register*                          script  pr-register
#     check pr-follow:*                           show    pr-follow-notice
#     check supervision-host-return:*             show    host-return
#     check supervision-handoff:*                 script  host-handoff
#     check captain-hold-due:*                    show    hold-due
#     check quarterdeck-priority:* | attention-priority:*
#           quarterdeck-queue-order:*
#                                                 script  priority-reorder
#     check followup:*                            model   follow-up-due
#     check deploy-ready:*                        script  deploy-ready
#     check any other key                         model   unknown-check
#     signal *.turn-ended                         script  turn-ended-peek
#     signal, no readable status line             model   unreadable-signal
#     signal payload marked needs-decision: with no needs-decision line, unless
#       another line already needs a model        model   needs-decision-marker
#     signal, by each line's verb:
#       working | paused from a second mate, unless tagged [for=none]
#         (its own words may hold a finding or a request)
#                                                 model   mate-progress
#       working | paused otherwise                record  progress
#       captain-held                              record  held-receipt
#       resolved                                  script  resolved-key
#       any line tagged [for=captain] [class=outcome]
#                                                 show    captain-outcome
#       needs-decision for the captain, keyed, with a nonblank question
#         of at most 300 characters               show    captain-question
#       needs-decision failing that check         model   captain-question-malformed
#       needs-decision [for=firstmate]            model   firstmate-question
#       blocked                                   model   blocked
#       failed                                    model   failed
#       done from a second mate, tagged [for=none]
#         (its own home lands that work)          record  progress
#       done on a scout                           model   scout-done
#       done on a ship with yolo on whose line reports checks green
#                                                 script  ship-done-green-approved
#       done otherwise                            model   done-review
#       a line tagged [for=none] and [class=progress|receipt]
#                                                 record  tagged-receipt
#       any other verb                            model   unknown-signal
#     any other kind                              model   unknown-kind
#   A line's [for=] and [class=] tags (bin/fm-classify-lib.sh owns their
#   grammar) are read when present; status_line_route_tags supplies the
#   verb's defaults when they are absent.
#
#   A signal event may carry several status lines: each is classed and the most
#   severe verdict stands (model, then show, script, record; the later line on a
#   tie).
#
#   classify prints `class=<class> rule=<rule>`; <status-lines> is newline
#   separated and <payload> is the wake row's payload.
#   log-queue classes every row of this home's state/.wake-queue above the
#   state/.router-verdict-seq high-water mark and records each verdict as a
#   router.verdict fleet-ledger event (docs/fleet-ledger.md), then advances the
#   mark, so each sequence is logged once. It writes nothing unless
#   config/fleet-ledger exists, and it always exits 0 so a caller's result never
#   depends on it. bin/fm-wake-drain.sh calls it before every presentation, so
#   the actor that drains a row (FM_SUPERVISION_ACTOR, main when unset) is
#   recorded beside the verdict, as is the time the row was queued.
#   list-queue prints one `<epoch> TAB <seq> TAB <task or -> TAB <kind> TAB
#   <class> TAB <rule>` line for every row now in the queue and records nothing.
#   A signal row's lines are those the drain has not yet presented from the
#   task's status log, or its latest line when none is unread. A row's task is
#   the status file's (signal), the one whose metadata records the endpoint
#   (stale), or the one a task-specific check key names; its metadata supplies
#   kind and yolo.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

ROUTER_CLASS='' ROUTER_RULE=''
verdict() { ROUTER_CLASS=$1 ROUTER_RULE=$2; }

# route_signal_line <status-line> <task-kind> <yolo>
route_signal_line() {
  local line=$1 task_kind=$2 yolo=$3 verb head tags for class key text
  status_line_verb "$line" verb
  head=${line%%:*}
  status_line_route_tags "$line" tags
  # The line's own tags win; status_line_route_tags adds only the missing ones.
  tags="$head$tags"
  for='' class=''
  [[ $tags =~ \[for=([a-z]+)\] ]] && for=${BASH_REMATCH[1]}
  [[ $tags =~ \[class=([a-z]+)\] ]] && class=${BASH_REMATCH[1]}
  text=${line#*:}
  text=${text# }
  case "$line" in *:*) ;; *) text='' ;; esac
  case "$verb" in
    working|paused)
      # Only a tag the line itself carries counts, never the verb's default.
      case "$task_kind:$head" in
        secondmate:*\[for=none\]*) verdict record progress ;;
        secondmate:*) verdict model mate-progress ;;
        *) verdict record progress ;;
      esac
      return ;;
    captain-held) verdict record held-receipt; return ;;
  esac
  if [ "$verb" = resolved ]; then verdict script resolved-key; return; fi
  if [ "$for:$class" = captain:outcome ]; then verdict show captain-outcome; return; fi
  case "$verb" in
    needs-decision)
      if [ "$for" = captain ]; then
        key=$(_fm_decision_key "$line" 2>/dev/null) || key=''
        if [ -n "$key" ] && [ "$key" != default ] && [ -n "${text//[[:space:]]/}" ] && [ "${#text}" -le 300 ]; then
          verdict show captain-question
        else
          verdict model captain-question-malformed
        fi
      else
        verdict model firstmate-question
      fi
      return ;;
    blocked) verdict model blocked; return ;;
    failed) verdict model failed; return ;;
    done)
      case "$task_kind:$head" in secondmate:*\[for=none\]*) verdict record progress; return ;; esac
      if [ "$task_kind" = scout ]; then verdict model scout-done; return; fi
      if [ "$task_kind" = ship ] && [ "$yolo" = on ]; then
        case "$text" in *"checks green"*) verdict script ship-done-green-approved; return ;; esac
      fi
      verdict model done-review; return ;;
  esac
  case "$head" in
    *\[for=*) case "$head" in
      *\[class=progress\]*|*\[class=receipt\]*) [ "$for" != none ] || { verdict record tagged-receipt; return; } ;;
    esac ;;
  esac
  verdict model unknown-signal
}

# route_signal_lines <status-lines> <task-kind> <yolo> <payload>
route_signal_lines() {
  local line verb rank best=0 best_class='' best_rule='' asked=0
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    route_signal_line "$line" "$2" "$3"
    case "$ROUTER_CLASS" in model) rank=4 ;; show) rank=3 ;; script) rank=2 ;; *) rank=1 ;; esac
    [ "$rank" -lt "$best" ] || { best=$rank best_class=$ROUTER_CLASS best_rule=$ROUTER_RULE; }
    status_line_verb "$line" verb
    [ "$verb" != needs-decision ] || asked=1
  done <<< "$1"
  if [ "$best" -eq 0 ]; then
    verdict model unreadable-signal
  elif [ "$best" -lt 4 ] && [ "$asked" -eq 0 ] && [[ $4 == needs-decision:* ]]; then
    verdict model needs-decision-marker
  else
    verdict "$best_class" "$best_rule"
  fi
}

# route <kind> <key> <status-lines> <task-kind> <yolo> <payload>
route() {
  local kind=$1 key=$2 lines=$3 task_kind=$4 yolo=$5 payload=$6
  case "$kind" in
    heartbeat) verdict model heartbeat-review ;;
    stale) verdict script stale-peek ;;
    check)
      case "$key" in
        inbox:*|mail*) verdict model captain-message ;;
        contribution-*) verdict model contribution-signal ;;
        merged-*) verdict script merged-refresh ;;
        pr-register*) verdict script pr-register ;;
        pr-follow:*) verdict show pr-follow-notice ;;
        supervision-host-return:*) verdict show host-return ;;
        supervision-handoff:*) verdict script host-handoff ;;
        captain-hold-due:*) verdict show hold-due ;;
        quarterdeck-priority:*|attention-priority:*|quarterdeck-queue-order:*) verdict script priority-reorder ;;
        followup:*) verdict model follow-up-due ;;
        deploy-ready:*) verdict script deploy-ready ;;
        *) verdict model unknown-check ;;
      esac ;;
    signal)
      case "$key" in
        *.turn-ended) verdict script turn-ended-peek ;;
        *) route_signal_lines "$lines" "$task_kind" "$yolo" "$payload" ;;
      esac ;;
    *) verdict model unknown-kind ;;
  esac
}

# meta_field <task> <field>: one field of state/<task>.meta, empty when absent.
meta_field() {
  local meta="$STATE/$1.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  sed -n "s/^$2=//p" "$meta" | head -n 1
}

# The task a task-specific check key names; empty for any other key.
check_task() {  # <key>
  local key=$1 task='' meta id
  case "$key" in
    merged-*) task=${key#merged-}; task=${task%%-http*} ;;
    pr-follow:*|quarterdeck-priority:*|attention-priority:*|quarterdeck-queue-order:*|reconcile-request:*|progress-orphan:*|auto-clear-refused:*|auto-cleared:*) task=${key#*:} ;;
    captain-hold-due:*|hold-sibling:*|open-decision:*|followup:*) task=${key#*:}; task=${task%%:*} ;;
    */*.check.sh)
      task=${key##*/}; task=${task%.check.sh}
      [ -f "$STATE/$task.meta" ] || task='' ;;
    parked-gate-*|local-gate-*|secondmate-*)
      for meta in "$STATE"/*.meta; do
        id=${meta##*/}; id=${id%.meta}
        case "$key" in
          *"-$id-"*|*"-$id") [ "${#id}" -le "${#task}" ] || task=$id ;;
        esac
      done ;;
  esac
  printf '%s' "$task"
}

# The task a wake row names, or empty when it names none.
row_task() {  # <kind> <key>
  local t=''
  case "$1" in
    signal) t=${2%.status}; t=${t%.turn-ended} ;;
    stale)
      t=$(window_to_task "$2" "$STATE")
      [ -f "$STATE/$t.meta" ] || t='' ;;
    check) t=$(check_task "$2") ;;
  esac
  case "$t" in ''|.*|*[!A-Za-z0-9._-]*) ;; *) printf '%s' "$t" ;; esac
}

# classify_row <row>: sets ROUTER_CLASS, ROUTER_RULE, ROUTER_TASK, ROUTER_SEQ, ROUTER_KIND.
ROUTER_TASK='' ROUTER_SEQ='' ROUTER_KIND=''
classify_row() {
  local epoch seq kind key payload task lines='' task_kind='' yolo='' status
  IFS=$'\t' read -r epoch seq kind key payload <<< "$1"
  : "$epoch"
  task=$(row_task "$kind" "$key")
  if [ -n "$task" ]; then
    status="$STATE/$task.status"
    if [ "$kind" = signal ] && [ -f "$status" ] && [ ! -L "$status" ]; then
      if lines=$(status_new_lines_since_cursor "$status" 2>/dev/null); then
        [ -n "$lines" ] || lines=$(last_status_line "$status" 2>/dev/null) || lines=''
      else
        lines=''
      fi
    fi
    task_kind=$(meta_field "$task" kind)
    yolo=$(meta_field "$task" yolo)
    [ -n "$task_kind" ] || task_kind=ship
  fi
  ROUTER_TASK=$task ROUTER_SEQ=$seq ROUTER_KIND=$kind
  route "$kind" "$key" "$lines" "$task_kind" "$yolo" "$payload"
}

log_queue() {
  local queue="$STATE/.wake-queue" mark="$STATE/.router-verdict-seq" lock="$STATE/.router-verdict.lock"
  local high=0 row seq top batch='' actor=${FM_SUPERVISION_ACTOR:-main}
  [ -e "$CONFIG/fleet-ledger" ] || return 0
  [ -f "$queue" ] && [ ! -L "$queue" ] || return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 0
  fm_lock_acquire_wait_bounded "$lock" 5 || return 0
  { IFS= read -r high < "$mark"; } 2>/dev/null || high=0
  case "$high" in ''|*[!0-9]*) high=0 ;; esac
  top=$high
  while IFS= read -r row || [ -n "$row" ]; do
    seq=$(printf '%s' "$row" | cut -f2)
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    [ "$seq" -gt "$high" ] || continue
    classify_row "$row"
    batch="$batch$ROUTER_SEQ"$'\t'"${ROUTER_TASK:--}"$'\t'"$ROUTER_KIND"$'\t'"$ROUTER_CLASS"$'\t'"$ROUTER_RULE"$'\t'"$actor"$'\t'"${row%%$'\t'*}"$'\n'
    [ "$seq" -le "$top" ] || top=$seq
  done < "$queue"
  if [ -n "$batch" ] \
    && printf '%s' "$batch" | "$SCRIPT_DIR/fm-fleet-ledger.sh" router_verdicts >/dev/null 2>&1; then
    printf '%s\n' "$top" > "$mark.tmp" && mv -f "$mark.tmp" "$mark"
  fi
  fm_lock_release "$lock"
  return 0
}

list_queue() {
  local row
  [ -f "$STATE/.wake-queue" ] && [ ! -L "$STATE/.wake-queue" ] || return 0
  while IFS= read -r row || [ -n "$row" ]; do
    case "$row" in [0-9]*$'\t'[0-9]*$'\t'*) ;; *) continue ;; esac
    classify_row "$row"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${row%%$'\t'*}" "$ROUTER_SEQ" "${ROUTER_TASK:--}" "$ROUTER_KIND" "$ROUTER_CLASS" "$ROUTER_RULE"
  done < "$STATE/.wake-queue"
}

case "${1:-}" in
  classify)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    route "$2" "$3" "${4:-}" "${5:-ship}" "${6:-}" "${7:-}"
    printf 'class=%s rule=%s\n' "$ROUTER_CLASS" "$ROUTER_RULE"
    ;;
  log-queue)
    log_queue
    exit 0
    ;;
  list-queue) list_queue ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
