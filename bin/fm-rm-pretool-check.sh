#!/usr/bin/env bash
# Stable PreToolUse transport for the rm-guard command policy.
#
# Claude Code stops at a permission prompt, even in bypass permissions mode, for
# an rm or rmdir whose path falls to the filesystem root when a variable in it is
# empty, such as rm $S/[12].md. This hook refuses that command first and hands
# the session the rewrite that runs without a prompt.
# bin/fm-rm-command-policy.mjs is the sole owner of the block/allow decision, and
# docs/rm-guard.md of the contract and the recorded evidence. This wrapper only
# acquires the payload, invokes that policy, and renders the answer. It never
# executes, sources, evaluates, or expands the command.
#
# It runs in every Claude Code session Firstmate starts: the tracked
# .claude/settings.json registers it for supervisor sessions, and
# bin/fm-spawn.sh writes it into each worker's own settings.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-rm-pretool-check.sh
#   bin/fm-rm-pretool-check.sh --command '<cmd>'
#
# Exit/output contract:
#   ALLOW - exit 0 and no output.
#   DENY - exit 2 and one "[<code>] <reason>" line on stderr, which Claude Code
#          returns to the session as the tool result.
#   FAIL OPEN - an unreadable payload, a payload from another host that also
#          loads Claude settings, missing jq or Node, or an invalid policy
#          response: exit 0. Claude Code's own prompt is still behind this hook.
set -u

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }

case ${BASH_SOURCE[0]} in
  */*) SELF_DIR=${BASH_SOURCE[0]%/*}; SELF_DIR=${SELF_DIR:-/} ;;
  *) SELF_DIR=. ;;
esac

CMD=''
case "${1:-}" in
  '')
    PAYLOAD=$(cat 2>/dev/null || true)
    # The refused shape always holds a variable, a slash, and the command name.
    case "$PAYLOAD" in *rm*) ;; *) exit 0 ;; esac
    case "$PAYLOAD" in *'$'*|*'\u'*) ;; *) exit 0 ;; esac
    command -v jq >/dev/null 2>&1 || exit 0
    # shellcheck source=bin/fm-hook-host-lib.sh
    . "$SELF_DIR/fm-hook-host-lib.sh"
    ! fm_hook_payload_is_foreign_host "$PAYLOAD" || exit 0
    CMD=$(jq -r '.tool_input.command // empty' <<<"$PAYLOAD" 2>/dev/null) || exit 0
    ;;
  --command)
    [ "$#" -eq 2 ] || { echo "error: --command requires one value" >&2; exit 2; }
    CMD=$2
    ;;
  -h|--help) usage; exit 0 ;;
  *) echo "error: unknown argument: $1" >&2; exit 2 ;;
esac

RM_WORD='(^|[^[:alnum:]_.-])rm(dir)?[[:space:]]'
[[ $CMD =~ $RM_WORD ]] || exit 0
case "$CMD" in *'$'*/*) ;; *) exit 0 ;; esac
command -v node >/dev/null 2>&1 || exit 0

VERDICT=$(node "$SELF_DIR/fm-rm-command-policy.mjs" --command "$CMD" 2>/dev/null) || exit 0
TAB=$'\t'
case "$VERDICT" in
  deny"$TAB"?*"$TAB"?*) ;;
  *) exit 0 ;;
esac
VERDICT=${VERDICT#*"$TAB"}
printf '[%s] %s\n' "${VERDICT%%"$TAB"*}" "${VERDICT#*"$TAB"}" >&2
exit 2
