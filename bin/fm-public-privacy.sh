#!/usr/bin/env bash
# fm-public-privacy.sh - Git 2.54+ machine-wide privacy hook manager and gh PR
# text redaction wrapper for public repos (reusing bin/fm-private-names.sh).
# Usage: fm-public-privacy.sh install [--config <dir>] [--enforce <axi-toolkit|all|list>] [--gh-dir <dir>]
#        fm-public-privacy.sh status|remove [--gh-dir <dir>]
#        fm-public-privacy.sh hook <pre-commit|commit-msg|pre-push> [git-args...]
# A symlink named `gh` runs the wrapper. On a public or unknown target it
# refuses `pr create` without --title and --body/--body-file or with --web,
# --editor or --recover, and `pr edit` that would prompt.
# Uses Git 2.54+ hook.<name>.event/.command in global git config, never core.hooksPath.
# Report-only everywhere by default, enforcing only on axi-toolkit; set
# hook.fm-public-privacy.enforce=all to enforce everywhere. No bypass switch.
set -u
export LC_ALL=C

real_path() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
SELF=$(real_path "${BASH_SOURCE[0]}")
SCANNER="$(dirname "$SELF")/fm-private-names.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(dirname "$(dirname "$SELF")")}"
usage() { sed -n '2,/^set -u$/p' "$SELF" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-public-privacy: %s\n' "$1" >&2; exit "${2:-1}"; }
quote_sh() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
git_ge_254() { local v; v=$(git --version 2>/dev/null | sed -n 's/^git version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p'); [ -n "$v" ] && { [ "${v%%.*}" -gt 2 ] || { [ "${v%%.*}" -eq 2 ] && [ "${v#*.}" -ge 54 ]; }; }; }
cfg_dir() { [ -z "${FM_CONFIG_OVERRIDE:-}" ] || { printf '%s' "$FM_CONFIG_OVERRIDE"; return; }; local g; g=$(git config --global --get hook.fm-public-privacy.config </dev/null 2>/dev/null || true); printf '%s' "${g:-${FM_HOME:-$FM_ROOT}/config}"; }
resolve_project() {
  local u=${1:-} p=''
  case "$u" in ''|file://*|/*|./*|../*) u=$(git remote get-url origin </dev/null 2>/dev/null || printf '%s' "$u") ;; esac
  case "$u" in file://*|/*|./*|../*) p=$(basename "${u%.git}") ;; *://*) p=${u#*://}; p=${p#*/} ;; *:*) case "${u%%:*}" in */*) p=$(basename "$u") ;; *) p=${u#*:} ;; esac ;; *) p=$u ;; esac
  p=${p#/}; p=${p%.git}; p=${p%/}
  printf '%s' "${p:-$(basename "$(git rev-parse --show-toplevel </dev/null 2>/dev/null || printf '%s' "$PWD")")}"
}
is_enforced() {
  local p b item e; p=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]'); b=${p##*/}
  e=$(printf '%s' "${2:-axi-toolkit}" | tr '[:upper:],' '[:lower:] ')
  for item in $e; do case "$item" in all|"$p"|"$b") return 0 ;; esac; done; return 1
}
find_real_gh() {
  local d cand IFS=':'
  for d in $PATH; do
    cand="${d:-.}/gh"
    [ -x "$cand" ] && [ ! -d "$cand" ] && [ "$(real_path "$cand" 2>/dev/null || true)" != "$SELF" ] && { printf '%s' "$cand"; return 0; }
  done
  die "real gh binary not found on PATH" 127
}
cmd_install() {
  local cfg='' enforce='' gh_dir='' ev
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --config) [ "$#" -ge 2 ] || die "--config requires a directory" 2; cfg=$2; shift 2 ;;
      --enforce) [ "$#" -ge 2 ] || die "--enforce requires a value" 2; enforce=$2; shift 2 ;;
      --gh-dir) [ "$#" -ge 2 ] || die "--gh-dir requires a directory" 2; gh_dir=$2; shift 2 ;;
      *) die "unknown option: $1" 2 ;;
    esac
  done
  git_ge_254 || die "Git 2.54+ is required for config-based hooks"
  [ -n "$cfg" ] || cfg=$(cfg_dir); case "$cfg" in /*) ;; *) cfg="$PWD/$cfg" ;; esac
  [ -n "$enforce" ] || enforce=$(git config --global --get hook.fm-public-privacy.enforce 2>/dev/null || echo axi-toolkit)
  case "$(printf '%s' "$enforce" | tr '[:upper:]' '[:lower:]')" in ''|off|none|false|0|disable|disabled) die "invalid --enforce value (no bypass switch)" 2 ;; esac
  for ev in pre-commit commit-msg pre-push; do
    { git config --global "hook.fm-public-privacy-$ev.event" "$ev" && git config --global "hook.fm-public-privacy-$ev.command" "$(quote_sh "$SELF") hook $ev"; } || die "git config failed"
  done
  { git config --global hook.fm-public-privacy.config "$cfg" && git config --global hook.fm-public-privacy.enforce "$enforce"; } || die "git config failed"
  if [ -n "$gh_dir" ]; then
    mkdir -p "$gh_dir" || die "cannot create $gh_dir"
    if [ -e "$gh_dir/gh" ] || [ -L "$gh_dir/gh" ]; then { [ -L "$gh_dir/gh" ] && [ "$(real_path "$gh_dir/gh" 2>/dev/null || true)" = "$SELF" ]; } || die "refusing to overwrite non-wrapper $gh_dir/gh"; fi
    ln -sf "$SELF" "$gh_dir/gh" || die "failed to install gh wrapper"
  fi
  printf 'installed: yes\nenforce: %s\nconfig: %s\n' "$enforce" "$cfg"
}
cmd_status() {
  local gh_dir='' ok=1 ev cfg enforce list_st='missing' gh_st='inactive' gb
  while [ "$#" -gt 0 ]; do case "$1" in --gh-dir) [ "$#" -ge 2 ] || die "--gh-dir requires a directory" 2; gh_dir=$2; shift 2 ;; *) die "unknown option: $1" 2 ;; esac; done
  git_ge_254 || ok=0
  for ev in pre-commit commit-msg pre-push; do [ "$(git config --global --get "hook.fm-public-privacy-$ev.event" 2>/dev/null || true)" = "$ev" ] && [ -n "$(git config --global --get "hook.fm-public-privacy-$ev.command" 2>/dev/null || true)" ] || ok=0; done
  cfg=$(cfg_dir); enforce=$(git config --global --get hook.fm-public-privacy.enforce 2>/dev/null || echo axi-toolkit)
  if FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --full --diff </dev/null >/dev/null 2>&1; then list_st='present'; fi
  gb=$([ -n "$gh_dir" ] && printf '%s/gh' "$gh_dir" || command -v gh 2>/dev/null || true)
  [ -n "$gb" ] && [ "$(real_path "$gb" 2>/dev/null || true)" = "$SELF" ] && gh_st="active ($gb)"
  printf 'git: %s\ninstalled: %s\nenforce: %s\nconfig: %s\nlist: %s\ngh_wrapper: %s\n' "$(git --version 2>/dev/null || echo unknown)" "$([ "$ok" -eq 1 ] && echo yes || echo no)" "$enforce" "$cfg" "$list_st" "$gh_st"
  [ "$ok" -eq 1 ]
}
cmd_remove() {
  local gh_dir='' ev
  while [ "$#" -gt 0 ]; do case "$1" in --gh-dir) [ "$#" -ge 2 ] || die "--gh-dir requires a directory" 2; gh_dir=$2; shift 2 ;; *) die "unknown option: $1" 2 ;; esac; done
  for ev in pre-commit commit-msg pre-push; do git config --global --remove-section "hook.fm-public-privacy-$ev" 2>/dev/null || true; done
  git config --global --remove-section hook.fm-public-privacy 2>/dev/null || true
  if [ -n "$gh_dir" ] && [ -L "$gh_dir/gh" ] && [ "$(real_path "$gh_dir/gh" 2>/dev/null || true)" = "$SELF" ]; then rm -f "$gh_dir/gh"; fi
  printf 'installed: no\n'
}
cmd_hook() {
  local ev=${1:-}; shift || true; local cfg enforce proj ml='report-only' rc=0
  cfg=$(cfg_dir); enforce=$(git config --global --get hook.fm-public-privacy.enforce </dev/null 2>/dev/null || echo axi-toolkit)
  proj=$(resolve_project "$([ "$ev" = pre-push ] && printf '%s' "${2:-}" || true)"); is_enforced "$proj" "$enforce" && ml='enforce'
  case "$ev" in
    pre-commit) FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --pre-commit --full --project "$proj" --hook "$ev" --mode "$ml" || rc=$? ;;
    commit-msg) FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --commit-msg --full --project "$proj" --hook "$ev" --mode "$ml" "${1:-}" || rc=$? ;;
    pre-push) FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --pre-push --full --project "$proj" --hook "$ev" --mode "$ml" "${1:-}" "${2:-}" || rc=$? ;;
    *) die "unknown hook: $ev" 2 ;;
  esac
  case "$rc" in 0) return 0 ;; 3) [ "$ml" = enforce ] && return 1 || return 0 ;; *) return 1 ;; esac
}
cmd_gh_wrap() {
  local real_gh sub1='' sub2='' rarg='' uarg='' a f rest val_of='' title=0 body=0 unread=0 change=0 help=0 cfg turl='' proj rc=0 new_args=() spec
  real_gh=$(find_real_gh) || exit $?
  for a in "$@"; do
    if [ -n "$val_of" ]; then [ "$val_of" != R ] || rarg=$a; val_of=''; continue; fi
    case "$a" in
      --) ;;
      --help) help=1 ;;
      --repo) val_of=R ;;
      --repo=*) rarg=${a#--repo=} ;;
      --*)
        change=1
        case "${a%%=*}" in --title) title=1 ;; --body|--body-file) body=1 ;; --web|--editor|--recover) unread=1 ;; esac
        case "$a" in *=*) ;; --title|--body|--body-file|--base|--head|--assignee|--label|--milestone|--project|--reviewer|--template|--recover|--add-*|--remove-assignee|--remove-label|--remove-project|--remove-reviewer) val_of=long ;; esac ;;
      -?*)
        rest=${a#-}
        while [ -n "$rest" ]; do
          f=${rest:0:1}; rest=${rest:1}
          [ "$f" = R ] || change=1
          case "$f" in t) title=1 ;; b|F) body=1 ;; w|e) unread=1 ;; esac
          case "$f" in [aBbFHlmprTtR]) rest=${rest#=}; if [ -z "$rest" ]; then val_of=$f; elif [ "$f" = R ]; then rarg=$rest; fi; break ;; esac
        done ;;
      *) if [ -z "$sub1" ]; then sub1=$a; elif [ -z "$sub2" ]; then sub2=$a; elif [ -z "$uarg" ]; then uarg=$a; fi ;;
    esac
  done
  [ "$sub2" != new ] || sub2=create
  if [ "$sub1" != pr ] || [ "$help" -eq 1 ] || { [ "$sub2" != create ] && [ "$sub2" != edit ]; }; then exec "$real_gh" "$@"; fi
  local is_priv=0 origin_u='' upstream_u=''
  cfg=$(cfg_dir)
  case "$uarg" in
    https://*/pull/*|http://*/pull/*) turl=${uarg%/pull/*} ;;
    *)
      spec=${rarg:-${GH_REPO:-}}
      if [ -n "$spec" ]; then
        case "$spec" in *://*|*@*:*) turl=$spec ;; */*/*) turl="https://$spec" ;; */*) turl="https://${GH_HOST:-github.com}/$spec" ;; *) turl=$spec ;; esac
      fi ;;
  esac
  if [ -n "$turl" ]; then
    FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --is-private "$turl" && is_priv=1
  else
    origin_u=$(git remote get-url origin </dev/null 2>/dev/null || true)
    upstream_u=$(git remote get-url upstream </dev/null 2>/dev/null || true)
    if [ -n "$origin_u" ] || [ -n "$upstream_u" ]; then
      is_priv=1
      if [ -n "$origin_u" ] && ! FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --is-private "$origin_u"; then is_priv=0; turl=$origin_u; fi
      if [ -n "$upstream_u" ] && ! FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --is-private "$upstream_u"; then is_priv=0; turl=$upstream_u; fi
      [ -n "$turl" ] || turl=${upstream_u:-$origin_u}
    fi
  fi
  [ "$is_priv" -eq 1 ] && exec "$real_gh" "$@"
  if [ "$unread" -eq 1 ] || { [ "$sub2" = create ] && [ "$title$body" != 11 ]; } || { [ "$sub2" = edit ] && [ "$change" -eq 0 ]; }; then
    die "refusing gh pr $sub2 on a public project: pass --title and --body or --body-file (no --web, --editor or --recover)"
  fi
  proj=$(resolve_project "$turl"); FM_GH_WRAP_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-gh-privacy.XXXXXX") || exit 1
  trap 'rm -rf "${FM_GH_WRAP_TMP:-}"' EXIT
  FM_CONFIG_OVERRIDE="$cfg" bash "$SCANNER" --full --redact-gh "$FM_GH_WRAP_TMP" --project "$proj" -- "$@" > "$FM_GH_WRAP_TMP/args.z" || rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  while IFS= read -r -d '' a; do new_args+=("$a"); done < "$FM_GH_WRAP_TMP/args.z"
  if [ -f "$FM_GH_WRAP_TMP/stdin" ]; then "$real_gh" "${new_args[@]}" < "$FM_GH_WRAP_TMP/stdin"; else "$real_gh" "${new_args[@]}"; fi
}
[ "$(basename "$0")" != gh ] || { cmd_gh_wrap "$@"; exit $?; }
CMD=${1:-}
case "$CMD" in
  install) shift; cmd_install "$@" ;; status) shift; cmd_status "$@" ;; remove) shift; cmd_remove "$@" ;;
  hook) shift; cmd_hook "$@" ;; -h|--help|'') usage; [ -n "$CMD" ] || exit 2 ;; *) die "unknown command: $CMD" 2 ;;
esac
