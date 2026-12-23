#!/usr/bin/env bash
# fm-permission-lib.sh - records shared by the permission-prompt hook
# (bin/fm-permission-hook.sh) and its command (bin/fm-permission.sh).
#
# Sourced, never executed. The caller sets STATE and CONFIG and sources
# bin/fm-wake-lib.sh (process identity) and bin/fm-quarterdeck-lib.sh (the page's
# command and this home's id). docs/permission-prompts.md owns the contract.
#
# Files, all under state/permission-prompts/ and readable by the owner only:
#   open/<id>/request.json  one waiting prompt: id, kind (permission|question),
#                           session, home, tool, text, purpose, cwd, askedAt,
#                           answerable (false for a question only the session's
#                           own form can take), and pageKey with pageKeys once
#                           it is on the page: the keys of its card or of one
#                           card per question of a question form
#   open/<id>/payload.json  what Claude Code gave the hook
#   open/<id>/hook          pid and identity of the hook process holding it
#   open/<id>/answer.json   an answer left by bin/fm-permission.sh
#   open/<id>/settled       the prompt is over; what its page item is still owed
#   log.jsonl               one line per finished prompt, newest last
#
#   fm_permission_mode
#       Prints the fleet's setting, config/permission-prompts: `decide`,
#       `approve`, or `ask`. Absent, unreadable, or anything else is `decide`,
#       so a damaged file never approves.
#   fm_permission_live <open-dir>
#       0 while the hook process that holds the prompt is still running.
#   fm_permission_log <request-json> <answer> <by> <reason>
#       Append the finished prompt to the log. <answer> is allowed, refused,
#       answered, or ended; <by> is firstmate, setting, captain, or session.
#   fm_permission_page <command...>
#       Run one page command with a time limit, FM_PERMISSION_CLI_TIMEOUT
#       seconds (default 20), so a hung page never holds a decision back.
#   fm_permission_page_declares <cli> <command> <flag>
#       0 when the page command declares that flag, so only declared flags are
#       passed to whichever page command is installed.
#   fm_permission_page_close <request-json> <result> <status> <by>
#       Take the prompt's item, or each of a question form's cards, off the page,
#       saying what came of the answer on each card that was answered there,
#       and passing <result> and <by> as the close's reason and closer.
#       Returns 1 when the page did not take one of them.
#   fm_permission_settled <open-dir>
#       Close the page item of a prompt that was answered or ended, whose
#       settled file holds what to say, and forget the record once the page has
#       taken it. A record whose close failed stays, marked settled, and the
#       next sweep retries it. A settled record is never listed or answerable.

# shellcheck source=bin/fm-timeout-lib.sh
. "${BASH_SOURCE[0]%/*}/fm-timeout-lib.sh"

FM_PERMISSION_DIR="$STATE/permission-prompts"
FM_PERMISSION_LOG="$FM_PERMISSION_DIR/log.jsonl"
FM_PERMISSION_LOG_KEEP=2000

fm_permission_mode() {
  local mode=''
  [ ! -f "$CONFIG/permission-prompts" ] || mode=$(tr -d '[:space:]' 2>/dev/null <"$CONFIG/permission-prompts")
  case "$mode" in
    approve | ask) printf '%s\n' "$mode" ;;
    *) printf 'decide\n' ;;
  esac
}

fm_permission_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

fm_permission_id_valid() {  # <id>
  case "${1-}" in '' | .* | *[!A-Za-z0-9._-]*) return 1 ;; esac
}

fm_permission_put() {  # <file>: write stdin atomically
  cat >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"
}

fm_permission_live() {  # <open-dir>
  local pid identity
  IFS=$'\t' read -r pid identity 2>/dev/null <"$1/hook" || return 1
  fm_pid_alive "$pid" && [ "$(fm_pid_identity "$pid")" = "$identity" ]
}

fm_permission_log() {  # <request-json> <answer> <by> <reason>
  local lines
  jq -c --arg answer "$2" --arg by "$3" --arg reason "$4" --arg at "$(fm_permission_now)" \
    '{id, kind, session, home, tool, text, purpose, cwd, askedAt, answeredAt: $at, answer: $answer, by: $by, reason: $reason}' \
    <<<"$1" >>"$FM_PERMISSION_LOG" || return 1
  lines=$(wc -l <"$FM_PERMISSION_LOG")
  [ "$lines" -le $((FM_PERMISSION_LOG_KEEP + 500)) ] \
    || tail -n "$FM_PERMISSION_LOG_KEEP" "$FM_PERMISSION_LOG" | fm_permission_put "$FM_PERMISSION_LOG"
}

fm_permission_page() { fm_run_timed "${FM_PERMISSION_CLI_TIMEOUT:-20}" "$@"; }

fm_permission_page_declares() {  # <cli> <command> <flag>
  local help
  help=$(fm_permission_page "$1" "$2" --help 2>/dev/null) || return 1
  case "$help" in *"$3"*) return 0 ;; esac
  return 1
}

fm_permission_page_close() {  # <request-json> <result> <status> <by>
  local key cli show rc=0 do_result=0
  local -a text=()
  cli=$(fm_quarterdeck_cli "$CONFIG") || return 0
  key=$(jq -r '.pageKey // empty' <<<"$1")
  [ -n "$key" ] || return 0
  if fm_permission_page_declares "$cli" result --text; then
    do_result=1
    text=(--text "$2")
    ! fm_permission_page_declares "$cli" result --status || text+=(--status "$3")
  fi
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    show=$(fm_permission_page "$cli" show "$key" --json 2>/dev/null)
    if [ "$(jq -r '.item.status // empty' <<<"$show" 2>/dev/null)" = answered ]; then
      fm_permission_page "$cli" ack "$key" >/dev/null 2>&1
      [ "$do_result" = 1 ] && fm_permission_page "$cli" result "$key" "${text[@]}" >/dev/null 2>&1
    fi
    if ! fm_quarterdeck_resolve "$cli" "${FM_PERMISSION_CLI_TIMEOUT:-20}" "$key" "$2" "$4" "$2"; then
      # An item the page no longer knows needs no closing.
      show=$(fm_permission_page "$cli" show "$key" --json 2>&1) && rc=1
      case "$show" in *"no item with key"*) ;; *) rc=1 ;; esac
    fi
  done < <(jq -r '(((.pageKeys // []) + [.pageKey // empty]) | unique | .[])' <<<"$1")
  return $rc
}

fm_permission_settled() {  # <open-dir>
  local dir=$1 request result status by
  [ -f "$dir/settled" ] && [ -f "$dir/request.json" ] || return 0
  request=$(cat "$dir/request.json")
  result=$(jq -r '.result // ""' "$dir/settled" 2>/dev/null)
  status=$(jq -r '.status // "done"' "$dir/settled" 2>/dev/null)
  by=$(jq -r '.by // "session"' "$dir/settled" 2>/dev/null)
  if fm_permission_page_close "$request" "$result" "$status" "$by"; then
    rm -rf "${dir:?}"
  fi
}
