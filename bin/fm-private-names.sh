#!/usr/bin/env bash
# fm-private-names.sh - check added lines, added/renamed file names, and commit
# messages of every commit in a public repo range against a private-names list;
# print file:line only, never a list entry.
# Usage: fm-private-names.sh [--public] [--quiet-no-list] <repo> <base>..<head>
#        fm-private-names.sh --pre-push [--quiet-no-list] <remote-name> <remote-url>
#        fm-private-names.sh --diff [--quiet-no-list] [--commits-file <path>]
#        fm-private-names.sh --is-private [--provider <github|gitlab|forgejo>] <host> <path>
#        fm-private-names.sh --is-private <remote-url>
#        fm-private-names.sh --list-configured | -h | --help
# --pre-push runs in the pushing repository with git's pre-push ref lines on
# stdin and checks the commits the destination does not have yet. For a local
# path or file:// destination, visibility comes from origin.
# --is-private exits 0 when the repository is proven private on GitHub, GitLab,
# or Forgejo, and 1 when public or unknown.
# A --commits-file holds texts, each headed by a \001<label> line.
# List: the first non-empty non-# line of config/private-names-list is its path.
# Unconfigured: one stderr notice (unless --quiet-no-list), exit 0. Unreadable/invalid: exit 1.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG_FILE="$CONFIG/private-names-list"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-private-names: %s\n' "$1" >&2; exit "${2:-1}"; }

LIST_CONFIGURED=0 LIST_PATH=''
resolve_list() {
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

is_local_url() {  # <url>
  case "${1:-}" in
    '') return 1 ;;
    file://*|/*|./*|../*) return 0 ;;
    *://*) return 1 ;;
    *:*) case "${1%%:*}" in */*) return 0 ;; *) return 1 ;; esac ;;
    *) return 0 ;;
  esac
}

REMOTE_HOST='' REMOTE_PATH=''
parse_remote_url() {  # <url>
  local url=${1:-} rest auth
  REMOTE_HOST='' REMOTE_PATH=''
  case "$url" in
    https://*|http://*|ssh://*|git://*)
      rest=${url#*://}
      auth=${rest%%/*}
      [ "$auth" != "$rest" ] || return 1
      REMOTE_PATH=${rest#*/}
      auth=${auth##*@}
      REMOTE_HOST=${auth%%:*}
      ;;
    *:*)
      case "${url%%:*}" in */*) return 1 ;; esac
      auth=${url%%:*}
      REMOTE_HOST=${auth##*@}
      REMOTE_PATH=${url#*:}
      ;;
    *) return 1 ;;
  esac
  REMOTE_HOST=$(printf '%s' "$REMOTE_HOST" | tr '[:upper:]' '[:lower:]')
  REMOTE_PATH=${REMOTE_PATH#/}
  REMOTE_PATH=${REMOTE_PATH%.git}
  REMOTE_PATH=${REMOTE_PATH%/}
  [ -n "$REMOTE_HOST" ] && [ -n "$REMOTE_PATH" ]
}

repo_is_private_provider() {  # <provider> <host> <path> [forgejo-login]
  local provider=$1 host=$2 path=$3 login=${4:-} priv=''
  [ -n "$host" ] && [ -n "$path" ] || return 1
  case "$provider" in
    github)
      command -v gh >/dev/null 2>&1 || return 1
      priv=$(GH_HOST="$host" gh api "repos/$path" --jq '.private' 2>/dev/null || true)
      [ "$priv" = true ]
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
      priv=$(GITLAB_HOST="$host" glab api "projects/${path//\//%2F}" 2>/dev/null \
        | jq -r 'if type == "object" and (.visibility | type) == "string" then .visibility else "" end' 2>/dev/null || true)
      [ "$priv" = private ]
      ;;
    forgejo)
      command -v tea >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
      [ -n "$login" ] || login=$(fm_pr_forgejo_login "$host") || return 1
      priv=$(tea api --login "$login" --repo "$path" "/repos/{owner}/{repo}" 2>/dev/null \
        | jq -r 'if type == "object" and (.private | type) == "boolean" then (.private | tostring) else "" end' 2>/dev/null || true)
      [ "$priv" = true ]
      ;;
    *) return 1 ;;
  esac
}

repo_is_private_url() {  # <url>
  local url=${1:-} host path login
  is_local_url "$url" && return 1
  parse_remote_url "$url" || return 1
  host=$REMOTE_HOST path=$REMOTE_PATH
  if FM_CONFIG_OVERRIDE="$CONFIG" fm_github_host_allowed "$host"; then
    repo_is_private_provider github "$host" "$path"
    return $?
  fi
  if login=$(fm_pr_forgejo_login "$host" 2>/dev/null) && [ -n "$login" ]; then
    repo_is_private_provider forgejo "$host" "$path" "$login"
    return $?
  fi
  repo_is_private_provider gitlab "$host" "$path"
}

resolve_auto_base() {
  local r=$1 ref
  ref=$(git -C "$r" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
  for ref in $ref refs/remotes/origin/main refs/remotes/origin/master refs/heads/main refs/heads/master; do
    git -C "$r" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1 && { printf '%s' "$ref"; return 0; }
  done
  return 1
}

parse_diff() {
  awk -v mf="$1" -v tf="$2" -v nf="$3" '
    function rst() { cur = ""; in_h = 0; orem = 0; nrem = 0 }
    function unq(p,   o, i, d, c) {
      sub(/\t$/, "", p)
      if (p !~ /^".*"$/) { gsub(/\t/, "\\t", p); return p }
      p = substr(p, 2, length(p) - 2)
      while ((i = index(p, "\\"))) {
        o = o substr(p, 1, i - 1); p = substr(p, i + 1); d = substr(p, 1, 3)
        if (d ~ /^[23][0-7][0-7]$/) {
          o = o sprintf("%c", substr(d, 1, 1) * 64 + substr(d, 2, 1) * 8 + substr(d, 3, 1)); p = substr(p, 4)
        } else {
          c = substr(p, 1, 1); o = o ((c == "\"" || c == "\\") ? c : "\\" c); p = substr(p, 2)
        }
      }
      o = o p; gsub(/\t/, "\\t", o); return o
    }
    BEGIN { rst(); is_new = 0; cand = ""; in_mbox = 0 }
    in_h {
      c = substr($0, 1, 1)
      if (c == "+") { printf "%s\t%d\n", cur, ln >> mf; printf "%s\n", substr($0, 2) >> tf; ln++; nrem-- }
      else if (c == "-") orem--
      else if (c == " ") { ln++; orem--; nrem-- }
      else if (c != "\\") in_h = 0
      if (in_h && orem <= 0 && nrem <= 0) in_h = 0
      if (in_h || c == "+" || c == "-" || c == " " || c == "\\") next
    }
    /^From [0-9a-f]{40} / { rst(); is_new = 0; cand = ""; in_mbox = 1; next }
    /^diff --git / {
      rst(); is_new = 0; in_mbox = 0; cand = $0
      if (match(cand, / "b\/.*"$/)) { cand = unq(substr(cand, RSTART + 1)); sub(/^b\//, "", cand) }
      else {
        rest = substr(cand, 12); half = int((length(rest) - 5) / 2)
        if (half > 0 && length(rest) == 2 * half + 5 && substr(rest, 1, half + 2) == "a/" substr(rest, half + 6)) {
          cand = substr(rest, half + 6)
        } else {
          sub(/^diff --git a\/.* b\//, "", cand)
        }
      }
      next
    }
    in_mbox { next }
    /^new file mode / { is_new = 1; if (cand != "") print cand >> nf; next }
    /^rename to / { print unq(substr($0, 11)) >> nf; next }
    /^copy to / { print unq(substr($0, 9)) >> nf; next }
    /^\+\+\+ \/dev\/null$/ { rst(); next }
    /^\+\+\+ / {
      path = unq(substr($0, 5))
      if (sub(/^b\//, "", path)) { cur = path; if (is_new) { print cur >> nf; is_new = 0 } }
      next
    }
    /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ {
      h = $0; sub(/^@@ -/, "", h); sub(/ @@.*$/, "", h); split(h, p, " \\+")
      orem = (split(p[1], o, ",") == 2) ? o[2] + 0 : 1
      nc = split(p[2], nw, ","); ln = nw[1] + 0; nrem = (nc == 2) ? nw[2] + 0 : 1
      if (nrem > 0 && cur == "") exit 1
      in_h = (orem > 0 || nrem > 0)
    }'
}

parse_commits() {
  awk -v mf="$1" -v tf="$2" '
    BEGIN { label = "commit-message"; ln = 0 }
    /^\001/ { label = substr($0, 2); ln = 0; next }
    { ln++; printf "%s\t%d\n", label, ln >> mf; printf "%s\n", $0 >> tf }'
}

mode='git' force_public=0 quiet_no_list=0 commits_file='' provider=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --public) force_public=1; shift ;;
    --quiet-no-list) quiet_no_list=1; shift ;;
    --diff) mode='diff'; shift ;;
    --commits-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; commits_file=$2; shift 2 ;;
    --pre-push) mode='push'; shift ;;
    --is-private) mode='is-private'; shift ;;
    --provider) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; provider=$2; shift 2 ;;
    --list-configured) mode='list-configured'; shift ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done

if [ "$mode" = list-configured ]; then
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ]
  exit $?
fi
if [ "$mode" = is-private ]; then
  if [ -n "$provider" ]; then
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    repo_is_private_provider "$provider" "$1" "$2"
    exit $?
  fi
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  repo_is_private_url "$1"
  exit $?
fi
case "$mode" in
  git) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; repo=$1 range=$2 ;;
  push) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; repo=. remote_name=$1 remote_url=$2 ;;
  diff) [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
esac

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
if [ "$mode" = diff ]; then
  parse_diff "$tmp/meta" "$tmp/text" "$tmp/names" || die "cannot read a changed path in the diff"
  if [ -n "$commits_file" ]; then
    [ -r "$commits_file" ] || die "commits file cannot be read"
    parse_commits "$tmp/meta" "$tmp/text" < "$commits_file" || exit 1
  fi
else
  [ -d "$repo" ] || die "invalid repository"
  origin_url=$(git -C "$repo" remote get-url origin 2>/dev/null || true)
  if [ "$mode" = git ]; then
    [ "$force_public" -eq 0 ] && repo_is_private_url "$origin_url" && exit 0
    case "$range" in
      *...*) base_ref=${range%%...*}; head_ref=${range#*...} ;;
      *..*) base_ref=${range%%..*}; head_ref=${range#*..} ;;
      *) die "range must be <base>..<head>" 2 ;;
    esac
    [ -n "$head_ref" ] || die "range must be <base>..<head>" 2
    [ -n "$base_ref" ] || base_ref=$(resolve_auto_base "$repo") || die "cannot resolve base revision"
    base_sha=$(git -C "$repo" rev-parse --verify --quiet "${base_ref}^{commit}" 2>/dev/null) || die "cannot resolve base revision"
    head_sha=$(git -C "$repo" rev-parse --verify --quiet "${head_ref}^{commit}" 2>/dev/null) || die "cannot resolve head revision"
    revs=("$base_sha..$head_sha")
  else
    origin_private=1
    if is_local_url "$remote_url"; then
      repo_is_private_url "$origin_url" && exit 0
    else
      repo_is_private_url "$remote_url" && exit 0
      if [ "$origin_url" != "$remote_url" ] && repo_is_private_url "$origin_url"; then
        origin_private=0
      fi
    fi
    revs=() remote_has=()
    while read -r _ local_oid _ remote_oid || [ -n "${local_oid:-}" ]; do
      [ -n "${local_oid//0/}" ] || continue
      revs+=("$local_oid")
      ! git -C "$repo" cat-file -e "${remote_oid}^{commit}" 2>/dev/null || remote_has+=("$remote_oid")
    done
    [ "${#revs[@]}" -gt 0 ] || exit 0
    revs+=(--not "--remotes=$remote_name" "${remote_has[@]+"${remote_has[@]}"}")
    [ "$origin_private" -eq 0 ] || revs+=(--remotes=origin)
  fi
  log=(git -C "$repo" -c core.quotePath=false log --no-show-signature)
  changes=("${log[@]}" --root --diff-merges=remerge --format=)
  "${changes[@]}" --name-only -z --diff-filter=ACR "${revs[@]}" > "$tmp/names.z" || die "cannot list the commits"
  tr '\0' '\n' < "$tmp/names.z" | awk 'NF' > "$tmp/names"
  "${changes[@]}" -p -U0 --inter-hunk-context=0 --no-color --no-ext-diff --no-textconv --text \
    --no-relative --src-prefix=a/ --dst-prefix=b/ "${revs[@]}" > "$tmp/patch" || die "cannot read the commits"
  parse_diff "$tmp/meta" "$tmp/text" /dev/null < "$tmp/patch" || die "cannot read a changed path in the diff"
  "${log[@]}" --format='%x01commit:%h%n%B' "${revs[@]}" > "$tmp/messages" || die "cannot read the commit messages"
  parse_commits "$tmp/meta" "$tmp/text" < "$tmp/messages" || exit 1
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
      h[FNR] { out = (($1 in bad) ? "(redacted-file)" : $1) ":" $2; if (!seen[out]++) print out }' - "$tmp/meta"
  fi
fi
[ "$found" -ne 0 ] || exit 0
[ "$mode" != push ] || echo "fm-private-names: push refused: rewrite the unpushed commits to remove the name at each file and line; a fix-up commit still publishes it" >&2
exit 1
