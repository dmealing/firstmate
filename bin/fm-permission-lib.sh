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
#                           own form can take), and pageKey once it is on the page
#   open/<id>/payload.json  what Claude Code gave the hook
#   open/<id>/hook          pid and identity of the hook process holding it
#   open/<id>/answer.json   an answer left by bin/fm-permission.sh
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
#   fm_permission_page_close <request-json> [<answered: 0|1>] [<result>] [<status>]
#       Take the prompt's item off the page, saying what came of the answer
#       when there was one.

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

fm_permission_page_close() {  # <request-json> [<answered>] [<result>] [<status>]
  local key cli
  key=$(jq -r '.pageKey // empty' <<<"$1")
  [ -n "$key" ] && cli=$(fm_quarterdeck_cli "$CONFIG") || return 0
  if [ "${2:-0}" = 1 ]; then
    "$cli" ack "$key"
    "$cli" result "$key" --text "$3" --status "${4:-done}"
  fi >/dev/null 2>&1
  "$cli" resolve "$key" >/dev/null 2>&1
}
