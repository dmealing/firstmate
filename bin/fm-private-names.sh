#!/usr/bin/env bash
# fm-private-names.sh - check added lines, added/renamed file names, and commit
# messages in a public repo range against a private-names list; print file:line
# only, never a list entry.
# Usage: fm-private-names.sh [--public] [--quiet-no-list] [--base-branch <b>] <repo> <base>..<head>
#        fm-private-names.sh --diff [--quiet-no-list] [--commits-file <path>]
#        fm-private-names.sh --list-configured | -h | --help
# List: METAFORGE_DENYLIST, else first non-empty non-# line of config/private-names-list.
# Unconfigured: one stderr notice (unless --quiet-no-list), exit 0. Unreadable/invalid: exit 1.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG_FILE="$CONFIG/private-names-list"
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-private-names: %s\n' "$1" >&2; exit "${2:-1}"; }

LIST_CONFIGURED=0 LIST_PATH=''
resolve_list() {
  if [ -n "${METAFORGE_DENYLIST:-}" ]; then LIST_CONFIGURED=1 LIST_PATH=$METAFORGE_DENYLIST; return 0; fi
  [ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ] || return 0
  LIST_CONFIGURED=1
  [ -f "$CONFIG_FILE" ] && [ -r "$CONFIG_FILE" ] || die "configured list setting cannot be read"
  local line tilde='~'
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}; line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    case "$line" in \#*) continue ;; "$tilde") line=$HOME ;; "$tilde/"*) line="$HOME/${line#"$tilde/"}" ;; esac
    LIST_PATH=$line; return 0
  done < "$CONFIG_FILE"
  die "configured list setting is empty"
}

repo_is_private() {
  local url host path priv
  url=$(git -C "$1" remote get-url origin 2>/dev/null || true)
  case "$url" in
    https://*|http://*) host=${url#*://}; path=${host#*/}; host=${host%%/*} ;;
    ssh://*) host=${url#ssh://}; host=${host#*@}; path=${host#*/}; host=${host%%/*}; host=${host%%:*} ;;
    git@*:*|*:*/*) host=${url%%:*}; host=${host#*@}; path=${url#*:} ;;
    *) return 1 ;;
  esac
  path=${path%.git}; path=${path%/}
  [ -n "$host" ] && [ -n "$path" ] || return 1
  if [ "$host" = github.com ] || { [ -r "$CONFIG/github-hosts" ] && grep -Fxq "$host" "$CONFIG/github-hosts" 2>/dev/null; }; then
    command -v gh >/dev/null 2>&1 && priv=$(GH_HOST="$host" gh api "repos/$path" --jq '.private' 2>/dev/null || true) && [ "$priv" = true ]
    return $?
  fi
  return 1
}

resolve_auto_base() {
  local r=$1 b=${2:-} ref list
  if [ -n "$b" ]; then list="refs/remotes/origin/$b origin/$b $b"
  else
    ref=$(git -C "$r" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
    list="$ref refs/remotes/origin/main refs/remotes/origin/master refs/heads/main refs/heads/master"
  fi
  for ref in $list; do
    git -C "$r" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1 && { printf '%s' "$ref"; return 0; }
  done
  return 1
}

parse_diff() {
  awk -v mf="$1" -v tf="$2" -v nf="$3" '
    function rst() { cur = ""; in_h = 0; orem = 0; nrem = 0 }
    BEGIN { rst(); is_new = 0; cand = "" }
    in_h {
      c = substr($0, 1, 1)
      if (c == "+") { printf "%s\t%d\n", cur, ln >> mf; printf "%s\n", substr($0, 2) >> tf; ln++; nrem-- }
      else if (c == "-") orem--
      else if (c == " ") { ln++; orem--; nrem-- }
      else if (c != "\\") in_h = 0
      if (in_h && orem <= 0 && nrem <= 0) in_h = 0
      if (in_h || c == "+" || c == "-" || c == " " || c == "\\") next
    }
    /^diff --git / { rst(); is_new = 0; cand = $0; sub(/^diff --git a\/.* b\//, "", cand); next }
    /^new file mode / { is_new = 1; if (cand != "") print cand >> nf; next }
    /^rename to / { print substr($0, 11) >> nf; next }
    /^copy to / { print substr($0, 9) >> nf; next }
    /^\+\+\+ \/dev\/null$/ { rst(); next }
    /^\+\+\+ b\// { cur = substr($0, 7); if (is_new) { print cur >> nf; is_new = 0 }; next }
    /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ {
      if (cur == "") next
      h = $0; sub(/^@@ -/, "", h); sub(/ @@.*$/, "", h); split(h, p, " \\+")
      orem = (split(p[1], o, ",") == 2) ? o[2] + 0 : 1
      nc = split(p[2], nw, ","); ln = nw[1] + 0; nrem = (nc == 2) ? nw[2] + 0 : 1
      in_h = (orem > 0 || nrem > 0)
    }'
}

parse_commits() {
  awk -v mf="$1" -v tf="$2" '
    BEGIN { sha = "commit-message"; ln = 0 }
    /^===COMMIT [^=]+===$/ { sha = "commit:" substr($0, 11, length($0) - 13); ln = 0; next }
    { ln++; printf "%s\t%d\n", sha, ln >> mf; printf "%s\n", $0 >> tf }'
}

mode='git' force_public=0 quiet_no_list=0 commits_file='' base_branch=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --public) force_public=1; shift ;;
    --quiet-no-list) quiet_no_list=1; shift ;;
    --diff) mode='diff'; shift ;;
    --commits-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; commits_file=$2; shift 2 ;;
    --base-branch) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; base_branch=$2; shift 2 ;;
    --list-configured) mode='list-configured'; shift ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done

if [ "$mode" = list-configured ]; then
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -n "${METAFORGE_DENYLIST:-}" ] || [ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ]
  exit $?
fi
if [ "$mode" = git ]; then [ "$#" -eq 2 ] || { usage >&2; exit 2; }; repo=$1 range=$2
else [ "$#" -eq 0 ] || { usage >&2; exit 2; }; fi

resolve_list || exit 1
if [ "$LIST_CONFIGURED" -eq 0 ]; then
  [ "$quiet_no_list" -eq 1 ] || echo "fm-private-names: no private-names list configured; skipping" >&2
  exit 0
fi
[ -f "$LIST_PATH" ] && [ -r "$LIST_PATH" ] || die "configured private-names list cannot be read"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-private-names.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT
tr -d '\r' < "$LIST_PATH" | awk '!/^[[:space:]]*(#|$)/' > "$tmp/pat" || die "configured private-names list cannot be read"
[ -s "$tmp/pat" ] || exit 0
printf '' | grep -a -E -i -q -f "$tmp/pat" 2>/dev/null
case "$?" in 0|1) ;; *) die "configured private-names list has an invalid pattern" ;; esac

: > "$tmp/meta"; : > "$tmp/text"; : > "$tmp/names"; : > "$tmp/bad"
if [ "$mode" = git ]; then
  [ -d "$repo" ] || die "invalid repository"
  [ "$force_public" -eq 0 ] && repo_is_private "$repo" && exit 0
  case "$range" in
    *...*) base_ref=${range%%...*}; head_ref=${range#*...} ;;
    *..*) base_ref=${range%%..*}; head_ref=${range#*..} ;;
    *) die "range must be <base>..<head>" 2 ;;
  esac
  [ -n "$head_ref" ] || die "range must be <base>..<head>" 2
  [ -n "$base_ref" ] || base_ref=$(resolve_auto_base "$repo" "$base_branch") || die "cannot resolve base revision"
  base_sha=$(git -C "$repo" rev-parse --verify --quiet "${base_ref}^{commit}" 2>/dev/null) || die "cannot resolve base revision"
  head_sha=$(git -C "$repo" rev-parse --verify --quiet "${head_ref}^{commit}" 2>/dev/null) || die "cannot resolve head revision"
  mb=$(git -C "$repo" merge-base "$base_sha" "$head_sha" 2>/dev/null || printf '%s' "$base_sha")
  git -C "$repo" -c core.quotePath=false diff --name-only --diff-filter=ACR "$mb" "$head_sha" > "$tmp/names" || exit 1
  git -C "$repo" -c core.quotePath=false diff -U0 --no-color --no-ext-diff "$mb" "$head_sha" | parse_diff "$tmp/meta" "$tmp/text" /dev/null || exit 1
  git -C "$repo" log --format='===COMMIT %h===%n%B' "$base_sha..$head_sha" | parse_commits "$tmp/meta" "$tmp/text" || exit 1
else
  parse_diff "$tmp/meta" "$tmp/text" "$tmp/names" || exit 1
  if [ -n "$commits_file" ]; then
    [ -r "$commits_file" ] || die "commits file cannot be read"
    parse_commits "$tmp/meta" "$tmp/text" < "$commits_file" || exit 1
  fi
fi

match_paths() {
  [ -s "$1" ] || return 1
  local rc=0; grep -a -E -i -n -f "$tmp/pat" "$1" > "$tmp/h" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ] || die "pattern check failed"
  [ "$rc" -eq 0 ] && cut -d: -f1 "$tmp/h" | awk 'NR==FNR{h[$0]=1;next} h[FNR]' - "$1" >> "$2"
}
found=0
if [ -s "$tmp/names" ]; then
  sort -u "$tmp/names" > "$tmp/names.u"
  if match_paths "$tmp/names.u" "$tmp/bad"; then found=1; awk '{print "(added-file-name):0"}' "$tmp/bad"; fi
fi
[ ! -s "$tmp/meta" ] || { cut -f1 "$tmp/meta" | sort -u > "$tmp/ap"; match_paths "$tmp/ap" "$tmp/bad" || true; }
if [ -s "$tmp/text" ]; then
  rc=0; grep -a -E -i -n -f "$tmp/pat" "$tmp/text" > "$tmp/th" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ] || die "pattern check failed"
  if [ "$rc" -eq 0 ]; then
    found=1
    cut -d: -f1 "$tmp/th" | awk -F '\t' -v bf="$tmp/bad" '
      BEGIN { while ((getline b < bf) > 0) bad[b] = 1 }
      NR == FNR { h[$1] = 1; next }
      h[FNR] { print (($1 in bad) ? "(redacted-file)" : $1) ":" $2 }' - "$tmp/meta"
  fi
fi
[ "$found" -eq 0 ]
