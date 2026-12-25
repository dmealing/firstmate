#!/usr/bin/env bash
# fm-notes-audit.sh - run the report-only notes audit on the home's local model.
#
# Usage:
#   fm-notes-audit.sh due [--date YYYY-MM-DD]
#   fm-notes-audit.sh profile        # config-only checks; no server is asked
#   fm-notes-audit.sh check
#   fm-notes-audit.sh inventory
#   fm-notes-audit.sh run [--if-due] [--date YYYY-MM-DD]
#   fm-notes-audit.sh -h | --help
#
# The audit procedure itself is owned by .agents/skills/notes-audit/SKILL.md;
# this script owns its launch, its local-model gate, its cadence, and where the
# report lands. docs/configuration.md "Notes audit" owns config/notes-audit.json.
#
# due exits 0 when <date> (default: today, local time) is an audit Sunday: a
# Sunday a whole even number of weeks from the configured anchor Sunday, so a
# scheduler that fires every Sunday runs the audit every second Sunday. It
# exits 1 otherwise, and also when that date's report already exists, so a
# scheduler that retries the same day runs it once.
#
# check refuses, exit 3, unless the local-model profile is configured and its
# server answers. The profile is config/notes-audit.json's harness, which must
# be pi, and model, a pi "<provider>/<model-id>". The provider must be one this
# machine's pi declares in its own models.json (under PI_CODING_AGENT_DIR,
# default ~/.pi/agent) with a baseUrl, and the model entry's own baseUrl when it
# has one wins, exactly as pi resolves it. That baseUrl's host must be local: a
# loopback or private address literal (127.0.0.0/8, ::1, 10/8, 172.16/12,
# 192.168/16, 169.254/16, 100.64/10, fc00::/7), localhost, or a hostname the
# config lists in local_hosts. The server must then answer GET <baseUrl>/models
# with a 2xx status within five seconds. A built-in provider pi would reach
# without a local baseUrl is refused, so the audit can never run on a paid or
# subscription model: there is no fallback, and every refusal names what to fix.
#
# inventory prints one "<label>\t<path>" line per existing input file: each
# audited home's data/learnings.md, data/captain.md, and data/captain-shared.md,
# then every *.md file directly inside each memory directory. The audited homes
# are FM_HOME ("primary") and every local secondmate route in its
# data/secondmates.md (parsed by bin/fm-secondmate-registry-lib.sh); a remote
# route is printed as "skipped-remote\t<id>" because its notes live on another
# host. The memory directories are config/notes-audit.json's memory_dirs plus,
# for each audited home that has one, Claude Code's per-project memory
# directory (<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<home path with every
# character other than a letter or digit replaced by "-">/memory).
#
# run performs check and inventory, then launches pi non-interactively on the
# profile's model with only its read, grep, find, and ls tools, no bash, edit,
# or write tool, no extensions, MCP servers, skills, prompt templates, or
# context files, and no saved session; the skill text and the inventory are its
# whole prompt. The audit therefore cannot change a note: the only file this
# run writes is the report, data/notes-audit/<date>.md in FM_HOME, which pi's
# final answer becomes, published atomically. An existing report for the date
# is never overwritten (exit 1). With --if-due, a date that is not due exits 0
# silently having done nothing, so a weekly scheduler mails nothing off-week. The pi run is bounded by FM_NOTES_AUDIT_TIMEOUT seconds
# (default 3600); a timeout, a pi failure, or an empty answer writes no report
# and exits 1.
#
# Exit codes: 0 done (or not due), 1 not due for `due`, or a failed run, 2 usage
# or malformed configuration, 3 refused for want of a usable local model.
#
# Nothing here installs a schedule; docs/configuration.md "Notes audit" gives
# the cron and systemd timer lines an operator installs.
set -euo pipefail

FM_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_DEFAULT_ROOT="$(cd "$FM_SCRIPT_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONF_FILE="$CONFIG/notes-audit.json"
SKILL_FILE="$FM_ROOT/.agents/skills/notes-audit/SKILL.md"
DEFAULT_ANCHOR=2026-01-04

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$FM_SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,/^set -euo pipefail$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

die_usage() {
  echo "error: $1" >&2
  echo "usage: fm-notes-audit.sh due|profile|check|inventory|run [--if-due] [--date YYYY-MM-DD]" >&2
  exit 2
}

refuse() {
  echo "REFUSED: notes audit: $1" >&2
  exit 3
}

# Days since 1970-01-01 for a proleptic Gregorian YYYY-MM-DD, in pure bash so
# GNU and BSD date never disagree (Hinnant's days_from_civil).
days_from_civil() {  # <YYYY-MM-DD>
  local y m d era yoe doy doe
  [[ "$1" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] || return 1
  y=$((10#${BASH_REMATCH[1]})); m=$((10#${BASH_REMATCH[2]})); d=$((10#${BASH_REMATCH[3]}))
  [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] && [ "$d" -le 31 ] || return 1
  [ "$m" -le 2 ] && y=$((y - 1))
  era=$(( (y >= 0 ? y : y - 399) / 400 ))
  yoe=$(( y - era * 400 ))
  doy=$(( (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1 ))
  doe=$(( yoe * 365 + yoe / 4 - yoe / 100 + doy ))
  printf '%s\n' $(( era * 146097 + doe - 719468 ))
}

# 0 = Sunday; 1970-01-01 was a Thursday.
weekday_of_days() { printf '%s\n' $(( (($1 % 7) + 7 + 4) % 7 )); }

config_field() {  # <jq filter>
  [ -f "$CONF_FILE" ] || return 0
  jq -r "$1 // empty" "$CONF_FILE"
}

validate_config() {
  command -v jq >/dev/null 2>&1 || { echo "error: jq is required to read $CONF_FILE" >&2; exit 2; }
  [ -f "$CONF_FILE" ] || return 0
  if ! jq -e '
      type == "object"
      and ((.harness // "pi") | type == "string")
      and ((.model // "") | type == "string")
      and ((.anchor // "") | type == "string")
      and ((.memory_dirs // []) | type == "array" and all(.[]; type == "string"))
      and ((.local_hosts // []) | type == "array" and all(.[]; type == "string"))
    ' "$CONF_FILE" >/dev/null 2>&1; then
    echo "error: $CONF_FILE is not valid notes-audit configuration (see docs/configuration.md \"Notes audit\")" >&2
    exit 2
  fi
}

ANCHOR_DAYS=
resolve_anchor() {
  local anchor
  anchor=$(config_field .anchor)
  [ -n "$anchor" ] || anchor=$DEFAULT_ANCHOR
  ANCHOR_DAYS=$(days_from_civil "$anchor") || { echo "error: anchor '$anchor' in $CONF_FILE is not a YYYY-MM-DD date" >&2; exit 2; }
  [ "$(weekday_of_days "$ANCHOR_DAYS")" = 0 ] \
    || { echo "error: anchor '$anchor' in $CONF_FILE is not a Sunday" >&2; exit 2; }
}

report_path() { printf '%s/notes-audit/%s.md\n' "$DATA" "$1"; }

# Prints why <date> is not due and returns 1, or returns 0 silently.
date_is_due() {  # <YYYY-MM-DD>
  local date=$1 days
  days=$(days_from_civil "$date") || die_usage "--date must be YYYY-MM-DD"
  resolve_anchor
  if [ "$(weekday_of_days "$days")" != 0 ]; then
    echo "not due: $date is not a Sunday"
    return 1
  fi
  if [ $(( ((days - ANCHOR_DAYS) / 7) % 2 )) -ne 0 ]; then
    echo "not due: $date is the off-week Sunday of the fortnight"
    return 1
  fi
  if [ -e "$(report_path "$date")" ]; then
    echo "not due: the report for $date already exists"
    return 1
  fi
}

host_is_local() {  # <host>
  local host=$1 a b listed
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  case "$host" in
    localhost|*.localhost|::1|'[::1]') return 0 ;;
    \[f[cd]*\]) return 0 ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
    case "$a" in
      127|10) return 0 ;;
      192) [ "$b" = 168 ] && return 0 ;;
      172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 0 ;;
      169) [ "$b" = 254 ] && return 0 ;;
      100) [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 0 ;;
    esac
    return 1
  fi
  while IFS= read -r listed; do
    [ -n "$listed" ] || continue
    [ "$(printf '%s' "$listed" | tr '[:upper:]' '[:lower:]')" = "$host" ] && return 0
  done <<EOF
$(config_field '.local_hosts[]?')
EOF
  return 1
}

MODEL=
BASE_URL=
check_profile() {
  local harness
  harness=$(config_field .harness)
  [ -n "$harness" ] || harness=pi
  [ "$harness" = pi ] || refuse "harness '$harness' in $CONF_FILE is not pi; the audit runs only on pi's local model"
  MODEL=$(config_field .model)
  case "$MODEL" in
    */*) ;;
    *) refuse "no local-model profile: $CONF_FILE needs model as \"<pi provider>/<model id>\"" ;;
  esac
  [ -n "${MODEL%%/*}" ] && [ -n "${MODEL#*/}" ] || refuse "model '$MODEL' in $CONF_FILE is not \"<pi provider>/<model id>\""
}

check_local_model() {
  local provider model_id models_json host rest code
  [ -f "$CONF_FILE" ] || refuse "no local-model profile: $CONF_FILE does not exist (see docs/configuration.md \"Notes audit\")"
  check_profile
  provider=${MODEL%%/*}
  model_id=${MODEL#*/}
  command -v pi >/dev/null 2>&1 || refuse "pi is not on PATH"
  command -v curl >/dev/null 2>&1 || refuse "curl is required to check the local server"
  models_json="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/models.json"
  [ -f "$models_json" ] || refuse "pi declares no local provider: $models_json does not exist"
  BASE_URL=$(jq -r --arg p "$provider" --arg m "$model_id" '
      .providers[$p] as $prov
      | if ($prov | type) != "object" then empty
        else ((($prov.models // []) | map(select(.id == $m)) | first | .baseUrl?) // $prov.baseUrl // empty)
        end' "$models_json" 2>/dev/null) \
    || refuse "cannot read $models_json"
  [ -n "$BASE_URL" ] \
    || refuse "pi provider '$provider' has no baseUrl in $models_json, so pi would not reach a local server for $MODEL"
  case "$BASE_URL" in
    http://*|https://*) ;;
    *) refuse "pi provider '$provider' baseUrl '$BASE_URL' is not an http(s) URL" ;;
  esac
  rest=${BASE_URL#*://}
  rest=${rest%%/*}
  case "$rest" in
    \[*\]*) host="${rest%%]*}]" ;;
    *) host=${rest%%:*} ;;
  esac
  host_is_local "$host" \
    || refuse "pi provider '$provider' reaches $host, which is not a local address; add it to local_hosts in $CONF_FILE only if it is a machine you run"
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "${BASE_URL%/}/models" 2>/dev/null || true)
  case "$code" in
    2??) ;;
    *) refuse "local server ${BASE_URL%/} is unreachable (GET /models answered '${code:-nothing}'); start it, then rerun" ;;
  esac
}

home_slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }

print_inventory() {
  local reg="$DATA/secondmates.md" line label home f dir claude_root i
  local -a homes=() labels=() mem_dirs=()
  homes+=("$FM_HOME"); labels+=(primary)
  if [ -f "$reg" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      secondmate_registry_parse_line "$line" || continue
      if [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ]; then
        printf 'skipped-remote\t%s\n' "$SECONDMATE_REGISTRY_ID"
        continue
      fi
      homes+=("$SECONDMATE_REGISTRY_HOME"); labels+=("secondmate:$SECONDMATE_REGISTRY_ID")
    done < "$reg"
  fi
  claude_root=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
  for i in "${!homes[@]}"; do
    home=${homes[$i]}; label=${labels[$i]}
    for f in learnings.md captain.md captain-shared.md; do
      if [ "$label" = primary ]; then
        [ ! -f "$DATA/$f" ] || printf '%s\t%s\n' "$label" "$DATA/$f"
      else
        [ ! -f "$home/data/$f" ] || printf '%s\t%s\n' "$label" "$home/data/$f"
      fi
    done
    dir="$claude_root/projects/$(home_slug "$home")/memory"
    [ ! -d "$dir" ] || mem_dirs+=("$dir")
  done
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    [ ! -d "$dir" ] || mem_dirs+=("$dir")
  done <<EOF
$(config_field '.memory_dirs[]?')
EOF
  for dir in "${mem_dirs[@]+"${mem_dirs[@]}"}"; do
    for f in "$dir"/*.md; do
      [ ! -f "$f" ] || printf 'memory\t%s\n' "$f"
    done
  done
}

DATE=
IF_DUE=0
parse_run_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --date) [ "$#" -ge 2 ] || die_usage "--date needs a value"; DATE=$2; shift 2 ;;
      --date=*) DATE=${1#--date=}; shift ;;
      --if-due) IF_DUE=1; shift ;;
      *) die_usage "unexpected argument '$1'" ;;
    esac
  done
  [ -n "$DATE" ] || DATE=$(date +%F)
  days_from_civil "$DATE" >/dev/null || die_usage "--date must be YYYY-MM-DD"
}

AUDIT_PROMPT_TMP=
run_audit() {
  local out inventory files report tmp rc=0 timeout
  if [ "$IF_DUE" = 1 ]; then
    date_is_due "$DATE" >/dev/null || return 0
  fi
  report=$(report_path "$DATE")
  [ ! -e "$report" ] || { echo "error: $report already exists; the audit for $DATE has run" >&2; exit 1; }
  check_local_model
  [ -f "$SKILL_FILE" ] || { echo "error: the audit procedure $SKILL_FILE is missing" >&2; exit 1; }
  inventory=$(print_inventory)
  files=$(printf '%s\n' "$inventory" | grep -v '^skipped-remote' || true)
  [ -n "$files" ] || { echo "error: nothing to audit: no curated notes or memory files were found" >&2; exit 1; }
  timeout=${FM_NOTES_AUDIT_TIMEOUT:-3600}
  case "$timeout" in ''|*[!0-9]*|0) die_usage "FM_NOTES_AUDIT_TIMEOUT must be a positive whole number of seconds" ;; esac
  AUDIT_PROMPT_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-notes-audit-prompt.XXXXXX")
  trap 'rm -f -- "${AUDIT_PROMPT_TMP:-}"' EXIT
  printf 'Run the notes audit described in the attached skill for %s, on the read-only tools you have.\nToday is %s.\nAudit exactly these files (label, tab, absolute path):\n%s\nReply with the complete report and nothing else.\n' \
    "$FM_HOME" "$DATE" "$inventory" > "$AUDIT_PROMPT_TMP"
  mkdir -p "$DATA/notes-audit"
  tmp=$(mktemp "$DATA/notes-audit/.$DATE.XXXXXX")
  out=$(cd "$FM_HOME" && fm_run_timed "$timeout" pi -p --no-session --offline \
      --no-extensions --no-mcp --no-skills --no-prompt-templates --no-context-files --no-approve \
      --tools read,grep,find,ls --model "$MODEL" "@$SKILL_FILE" < "$AUDIT_PROMPT_TMP") || rc=$?
  rm -f -- "$AUDIT_PROMPT_TMP"
  AUDIT_PROMPT_TMP=
  if [ "$rc" -ne 0 ] || [ -z "$(printf '%s' "$out" | tr -d '[:space:]')" ]; then
    rm -f "$tmp"
    if fm_timed_out "$rc"; then
      echo "error: the audit did not finish within ${timeout}s; no report was written" >&2
    else
      echo "error: pi exited $rc or answered nothing; no report was written" >&2
    fi
    exit 1
  fi
  {
    printf '<!-- notes audit %s; model %s at %s; report only: every item is a proposal -->\n' "$DATE" "$MODEL" "${BASE_URL%/}"
    printf '%s\n' "$out"
  } > "$tmp"
  if [ -e "$report" ] || ! mv -- "$tmp" "$report"; then
    rm -f "$tmp"
    echo "error: could not publish $report" >&2
    exit 1
  fi
  echo "notes audit report: $report"
}

cmd=${1:-}
[ "$#" -eq 0 ] || shift
case "$cmd" in
  -h|--help) usage; exit 0 ;;
  due)
    validate_config
    parse_run_args "$@"
    [ "$IF_DUE" = 0 ] || die_usage "--if-due applies to run"
    if date_is_due "$DATE"; then echo "due: $DATE"; exit 0; fi
    exit 1
    ;;
  profile)
    [ "$#" -eq 0 ] || die_usage "profile takes no arguments"
    validate_config
    resolve_anchor
    check_profile
    ;;
  check)
    [ "$#" -eq 0 ] || die_usage "check takes no arguments"
    validate_config
    check_local_model
    echo "ok: $MODEL at ${BASE_URL%/}"
    ;;
  inventory)
    [ "$#" -eq 0 ] || die_usage "inventory takes no arguments"
    validate_config
    print_inventory
    ;;
  run)
    validate_config
    parse_run_args "$@"
    run_audit
    ;;
  '') die_usage "a command is required" ;;
  *) die_usage "unknown command '$cmd'" ;;
esac
