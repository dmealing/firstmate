#!/usr/bin/env bash
# fm-private-names.sh - check added lines, added/renamed file names, and commit
# messages of every commit in a public repo range against a private-names list;
# print file:line only, never a list entry.
# Usage: fm-private-names.sh [--public] [--quiet-no-list] <repo> <base>..<head>
#        fm-private-names.sh --pre-push [--quiet-no-list] <remote-name> <remote-url>
#        fm-private-names.sh --diff [--quiet-no-list] [--commits-file <path>]
#        fm-private-names.sh --is-private [--provider <github|gitlab|forgejo>] <host> <path>
#        fm-private-names.sh --is-private <remote-url>
#        fm-private-names.sh --pre-commit|--commit-msg <file> [--full] [<repo>]
#        fm-private-names.sh --redact-gh <tmp-dir> [--project <name>] [--] <gh-args...>
#        fm-private-names.sh allow <hash> --reason "<why>" [--task <id>]
#        fm-private-names.sh --list-configured | -h | --help
# --full also checks home paths, host/account names (config/public-privacy-allow
# clears host/account), and branch names, exiting 3 on findings. Real binary
# payloads (NUL bytes) are skipped. When bin/fm-public-privacy.sh is installed,
# a missing/empty/unreadable list refuses on public/unknown targets in every mode.
# Every stop ends with an allow command for its first finding. allow records that
# SHA-256 hash of (label, exact line, file name, or branch name) with reason, UTC
# time, and task in one machine-wide private state file
# (state/private-names-allow.jsonl, mode 0600), never storing the matched text or
# any list entry; every stop reads it.
# --pre-push runs in the pushing repository with git's pre-push ref lines on
# stdin and checks the commits the destination does not have yet. For a local
# path or file:// destination, visibility comes from origin.
# --is-private exits 0 when the repository is proven private on GitHub, GitLab,
# or Forgejo, and 1 when public or unknown.
# A --commits-file holds texts, each headed by a \001<label> line.
# List: the first non-empty non-# line of config/private-names-list is its path;
# a config directory without that file uses the installed check's directory.
# Entries are matched with grep -E -i, one line at a time.
# Unconfigured: one stderr notice (unless --quiet-no-list), exit 0. Unreadable/invalid: exit 1.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
HOOK_CFG="$(git config --global --get hook.fm-public-privacy.config </dev/null 2>/dev/null || true)"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
if [ -n "${FM_PRIVATE_NAMES_ALLOW_STATE:-}" ]; then
  ALLOW_STATE_FILE="$FM_PRIVATE_NAMES_ALLOW_STATE"
else
  ALLOW_STATE_DIR="${HOOK_CFG:+$(dirname "$HOOK_CFG")/state}"
  [ -n "$ALLOW_STATE_DIR" ] || ALLOW_STATE_DIR="${FM_STATE_OVERRIDE:-}"
  [ -n "$ALLOW_STATE_DIR" ] || { case "$CONFIG" in */config) ALLOW_STATE_DIR="${CONFIG%/config}/state" ;; *) ALLOW_STATE_DIR="$FM_HOME/state" ;; esac; }
  ALLOW_STATE_FILE="$ALLOW_STATE_DIR/private-names-allow.jsonl"
fi
CONFIG_FILE="$CONFIG/private-names-list"
[ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ] || [ -z "$HOOK_CFG" ] || CONFIG_FILE="$HOOK_CFG/private-names-list"
ALLOW_FILE="$CONFIG/public-privacy-allow"
[ -e "$ALLOW_FILE" ] || [ -L "$ALLOW_FILE" ] || [ -z "$HOOK_CFG" ] || ALLOW_FILE="$HOOK_CFG/public-privacy-allow"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-private-names: %s\n' "$1" >&2; exit "${2:-1}"; }
hook_installed() { git config --global --get hook.fm-public-privacy-pre-push.command </dev/null >/dev/null 2>&1; }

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
      priv=$(GH_HOST="$host" gh api "repos/$path" --jq '.private' </dev/null 2>/dev/null || true)
      [ "$priv" = true ]
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
      priv=$(GITLAB_HOST="$host" glab api "projects/${path//\//%2F}" </dev/null 2>/dev/null \
        | jq -r 'if type == "object" and (.visibility | type) == "string" then .visibility else "" end' 2>/dev/null || true)
      [ "$priv" = private ]
      ;;
    forgejo)
      command -v tea >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
      [ -n "$login" ] || login=$(fm_pr_forgejo_login "$host" </dev/null) || return 1
      priv=$(tea api --login "$login" --repo "$path" "/repos/{owner}/{repo}" </dev/null 2>/dev/null \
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
    BEGIN { rst(); is_new = 0; cand = ""; in_mbox = 0; com = "" }
    in_h {
      c = substr($0, 1, 1)
      if (c == "+") { printf "%s\t%d\t%s\n", cur, ln, com >> mf; printf "%s\n", substr($0, 2) >> tf; ln++; nrem-- }
      else if (c == "-") orem--
      else if (c == " ") { ln++; orem--; nrem-- }
      else if (c != "\\") in_h = 0
      if (in_h && orem <= 0 && nrem <= 0) in_h = 0
      if (in_h || c == "+" || c == "-" || c == " " || c == "\\") next
    }
    /^\001commit:/ { rst(); is_new = 0; cand = ""; in_mbox = 0; com = substr($0, 9); next }
    /^From [0-9a-f]{40} / { rst(); is_new = 0; cand = ""; in_mbox = 1; com = substr($2, 1, 8); next }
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
    { ln++; printf "%s\t%d\t\n", label, ln >> mf; printf "%s\n", $0 >> tf }'
}

strip_binary_sections() {  # <repo-or-empty> <in-patch> <out-patch>
  [ -s "$2" ] || { : > "$3"; return 0; }
  python3 -I - "$1" "$2" "$3" <<'PY'
import re, subprocess, sys
repo, src, dst = sys.argv[1:4]
secs = [s for s in re.split(rb"(?m)^(?=diff --git |From [0-9a-f]{40} |\x01commit:)", open(src, "rb").read()) if s]
idx_oid = lambda s: (m.group(1).decode("ascii") if (m := re.search(rb"(?m)^index [0-9a-f]+\.\.([0-9a-f]+)", s)) and set(m.group(1)) != {ord("0")} else "")
need = sorted({o for s in secs if s.startswith(b"diff --git ") and b"\x00" not in s and (o := idx_oid(s))}) if repo else []
bcache = {}
if need:
    p = subprocess.Popen(["git", "-C", repo, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    p.stdin.write(("\n".join(need) + "\n").encode()); p.stdin.close()
    for o in need:
        hdr = p.stdout.readline(); parts = hdr.strip().split()
        if len(parts) < 3 or hdr.endswith(b" missing\n"): bcache[o] = False; continue
        sz = int(parts[2]); head = p.stdout.read(min(sz, 8000)); rem = sz - len(head) + 1
        while rem > 0 and (ch := p.stdout.read(min(rem, 65536))): rem -= len(ch)
        bcache[o] = (b"\x00" in head)
    p.wait()
open(dst, "wb").write(b"".join(
    b"\n".join(l for l in s.split(b"\n@@ ", 1)[0].split(b"\n") if not l.startswith(b"+++ ") and b"\x00" not in l) + b"\n"
    if s.startswith(b"diff --git ") and (b"\x00" in s or bcache.get(idx_oid(s), False)) else s for s in secs))
PY
}

if [ "${1:-}" = allow ]; then
  shift
  for _a in "$@"; do [ "$_a" != -h ] && [ "$_a" != --help ] || { usage; exit 0; }; done
  python3 -I - "$ALLOW_STATE_FILE" "${FM_TASK_ID:-}" "$@" <<'PY'
import argparse, json, os, re, sys, time
state_file, default_task = sys.argv[1], sys.argv[2]
def err(msg): sys.stderr.write(f"fm-private-names: {msg}\n"); sys.exit(2)
ap = argparse.ArgumentParser(add_help=False)
ap.add_argument("digest", nargs="?", default=""); ap.add_argument("--reason", default=""); ap.add_argument("--task", default=default_task)
ns, extra = ap.parse_known_args(sys.argv[3:])
if extra or not re.fullmatch(r"[0-9a-f]{64}", ns.digest): err('usage: fm-private-names.sh allow <hash> --reason "<why it is not a private name>" (the stop message prints the command)')
if not ns.reason.strip(): err('allow requires --reason "<why it is not a private name>"')
os.makedirs(os.path.dirname(os.path.abspath(state_file)), exist_ok=True)
fd = os.open(state_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
try:
    os.fchmod(fd, 0o600)
    rec = {"hash": ns.digest, "reason": ns.reason.strip(), "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "task": ns.task or "unknown"}
    os.write(fd, (json.dumps(rec, separators=(",", ":")) + "\n").encode("utf-8"))
finally: os.close(fd)
print(f"fm-private-names: allowed hash {ns.digest[:12]}")
PY
  exit $?
fi

mode='git' force_public=0 quiet_no_list=0 full_mode=0 commits_file='' provider='' project_label='' hook_label='' mode_label='enforce' redact_tmp=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --public) force_public=1; shift ;;
    --full) full_mode=1; shift ;; --project) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; project_label=$2; shift 2 ;;
    --hook) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; hook_label=$2; shift 2 ;; --mode) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; mode_label=$2; shift 2 ;;
    --quiet-no-list) quiet_no_list=1; shift ;;
    --diff) mode='diff'; shift ;;
    --commits-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; commits_file=$2; shift 2 ;;
    --pre-push) mode='push'; shift ;; --pre-commit) mode='pre-commit'; shift ;; --commit-msg) mode='commit-msg'; shift ;;
    --redact-gh) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; mode='redact-gh'; redact_tmp=$2; shift 2 ;;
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
  [ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ] || hook_installed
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
repo='' msg_file=''
case "$mode" in
  git) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; repo=$1 range=$2 ;;
  push) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; repo=. remote_name=$1 remote_url=$2 ;;
  pre-commit) [ "$#" -le 1 ] || { usage >&2; exit 2; }; repo=${1:-.} ;;
  commit-msg) [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { usage >&2; exit 2; }; msg_file=$1 repo=${2:-.} ;;
  diff) [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
  redact-gh) ;;
esac

origin_url='' origin_private=1
if [ "$mode" = git ] || [ "$mode" = push ] || [ "$mode" = pre-commit ] || [ "$mode" = commit-msg ]; then
  [ -d "$repo" ] || die "invalid repository"
  origin_url=$(git -C "$repo" remote get-url origin </dev/null 2>/dev/null || true)
  if [ "$mode" = push ]; then
    if is_local_url "$remote_url"; then repo_is_private_url "$origin_url" && exit 0
    else repo_is_private_url "$remote_url" && exit 0; [ "$origin_url" != "$remote_url" ] && repo_is_private_url "$origin_url" && origin_private=0; fi
  elif [ "$force_public" -eq 0 ]; then repo_is_private_url "$origin_url" && exit 0; fi
fi

REQUIRE_LIST=0; { hook_installed || [ "$full_mode" -eq 1 ]; } && REQUIRE_LIST=1
resolve_list || exit 1
if [ "$LIST_CONFIGURED" -eq 0 ]; then
  [ "$REQUIRE_LIST" -eq 0 ] || die "no private-names list configured; refusing to publish to a public project"
  [ "$quiet_no_list" -eq 1 ] || echo "fm-private-names: no private-names list configured; skipping" >&2
  [ "$mode" != redact-gh ] || printf '%s\0' "$@"
  exit 0
fi
[ -f "$LIST_PATH" ] && [ -r "$LIST_PATH" ] || die "configured private-names list cannot be read"
allow_path=''
if [ -e "$ALLOW_FILE" ] || [ -L "$ALLOW_FILE" ]; then { [ -f "$ALLOW_FILE" ] && [ -r "$ALLOW_FILE" ]; } || die "configured public-privacy-allow list cannot be read"; allow_path=$ALLOW_FILE; fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-private-names.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT
tr -d '\r' < "$LIST_PATH" | awk '!/^[[:space:]]*(#|$)/' > "$tmp/pat" || die "configured private-names list cannot be read"
if [ ! -s "$tmp/pat" ]; then
  [ "$REQUIRE_LIST" -eq 0 ] || die "configured private-names list is empty; refusing to publish to a public project"
  [ "$mode" != redact-gh ] || printf '%s\0' "$@"
  exit 0
fi
printf '' | grep -a -E -i -q -f "$tmp/pat" 2>/dev/null
[ "$?" -le 1 ] || die "configured private-names list has an invalid pattern"

: > "$tmp/meta"; : > "$tmp/text"; : > "$tmp/names"; : > "$tmp/branches"
if [ "$mode" = diff ]; then
  cat > "$tmp/patch.raw"; strip_binary_sections "" "$tmp/patch.raw" "$tmp/patch"
  parse_diff "$tmp/meta" "$tmp/text" "$tmp/names" < "$tmp/patch" || die "cannot read a changed path in the diff"
  if [ -n "$commits_file" ]; then
    [ -r "$commits_file" ] || die "commits file cannot be read"
    parse_commits "$tmp/meta" "$tmp/text" < "$commits_file" || exit 1
  fi
elif [ "$mode" = pre-commit ]; then
  br=$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true); [ -z "$br" ] || printf '%s\n' "$br" > "$tmp/branches"
  git -C "$repo" -c core.quotePath=false diff --cached --name-only -z --diff-filter=ACR > "$tmp/names.z" || die "cannot list staged files"
  tr '\0' '\n' < "$tmp/names.z" | awk 'NF' > "$tmp/names"
  git -C "$repo" -c core.quotePath=false diff --cached -U0 --inter-hunk-context=0 --no-color --no-ext-diff --no-textconv --text --no-relative --src-prefix=a/ --dst-prefix=b/ > "$tmp/patch.raw" || die "cannot read staged diff"
  strip_binary_sections "$repo" "$tmp/patch.raw" "$tmp/patch"
  parse_diff "$tmp/meta" "$tmp/text" /dev/null < "$tmp/patch" || die "cannot read a changed path in the diff"
elif [ "$mode" = commit-msg ]; then
  [ -f "$msg_file" ] && [ -r "$msg_file" ] || die "commit message file cannot be read"
  br=$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true); [ -z "$br" ] || printf '%s\n' "$br" > "$tmp/branches"
  { printf '\001commit-message\n'
    if [ "${GIT_EDITOR:-}" = : ]; then cat -- "$msg_file"
    else
      cc=$(git -C "$repo" config --get core.commentChar 2>/dev/null || echo '#'); [ "$cc" != auto ] || cc='#'
      awk -v c="$cc" 'index($0, c " ------------------------ >8 ------------------------") == 1 { exit } index($0, c) == 1 { $0 = "" } { print }' < "$msg_file"
    fi
  } | parse_commits "$tmp/meta" "$tmp/text" || exit 1
elif [ "$mode" = redact-gh ]; then
  want_stdin=0 prev=''
  for a in "$@"; do case "$prev:$a" in -*F:-|*--body-file:-) want_stdin=1 ;; esac; case "$a" in --body-file=-|-*F-|-*F=-) want_stdin=1 ;; esac; prev=$a; done
  [ "$want_stdin" -eq 0 ] || cat > "$tmp/in"
else
  if [ "$mode" = git ]; then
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
    revs=() remote_has=()
    while read -r local_ref local_oid remote_ref remote_oid || [ -n "${local_oid:-}" ]; do
      [ -n "${local_oid//0/}" ] || continue
      revs+=("$local_oid")
      ! git -C "$repo" cat-file -e "${remote_oid}^{commit}" 2>/dev/null || remote_has+=("$remote_oid")
      for br in "${remote_ref:-}" "${local_ref:-}"; do case "$br" in refs/heads/*) printf '%s\n' "${br#refs/heads/}" >> "$tmp/branches" ;; refs/tags/*) printf '%s\n' "${br#refs/tags/}" >> "$tmp/branches" ;; esac; done
    done
    [ "${#revs[@]}" -gt 0 ] || exit 0
    revs+=(--not "--remotes=$remote_name" "${remote_has[@]+"${remote_has[@]}"}")
    [ "$origin_private" -eq 0 ] || revs+=(--remotes=origin)
  fi
  log=(git -C "$repo" -c core.quotePath=false log --no-show-signature)
  changes=("${log[@]}" --root --diff-merges=remerge --format=)
  "${changes[@]}" --name-only -z --diff-filter=ACR "${revs[@]}" > "$tmp/names.z" || die "cannot list the commits"
  tr '\0' '\n' < "$tmp/names.z" | awk 'NF' > "$tmp/names"
  "${log[@]}" --root --diff-merges=remerge --format='%x01commit:%h' -p -U0 --inter-hunk-context=0 --no-color --no-ext-diff --no-textconv --text \
    --no-relative --src-prefix=a/ --dst-prefix=b/ "${revs[@]}" > "$tmp/patch.raw" || die "cannot read the commits"
  strip_binary_sections "$repo" "$tmp/patch.raw" "$tmp/patch"
  parse_diff "$tmp/meta" "$tmp/text" /dev/null < "$tmp/patch" || die "cannot read a changed path in the diff"
  "${log[@]}" --format='%x01commit:%h%n%B' "${revs[@]}" > "$tmp/messages" || die "cannot read the commit messages"
  parse_commits "$tmp/meta" "$tmp/text" < "$tmp/messages" || exit 1
fi

HOST_NAME=$(hostname 2>/dev/null || uname -n 2>/dev/null || true)
ACCOUNT_NAME=$(id -un 2>/dev/null || printf '%s' "${USER:-${LOGNAME:-}}")
py_rc=0
python3 -I - "$mode" "$full_mode" "$tmp/pat" "$allow_path" "${HOME:-}" "$HOST_NAME" "$ACCOUNT_NAME" \
  "$tmp/meta" "$tmp/text" "$tmp/names" "$tmp/branches" "$project_label" "$hook_label" "$mode_label" "$redact_tmp" "$tmp/in" \
  "$ALLOW_STATE_FILE" "$SCRIPT_SELF" "$@" <<'PY' || py_rc=$?
import collections, hashlib, json, os, re, shlex, subprocess, sys
(mode, full_arg, pat_path, allow_path, home_dir, host_name, acct_name,
 meta_path, text_path, names_path, branches_path, proj_lbl, hook_lbl, mode_lbl, redact_tmp, stdin_src,
 allow_state_path, self_bin) = sys.argv[1:19]
extra, full = sys.argv[19:], (full_arg == "1" or mode == "redact-gh")
def err(msg): sys.stderr.write(f"fm-private-names: {msg}\n"); sys.exit(1)
enc = lambda v: v.encode("utf-8", errors="surrogateescape")
def read_lines(path): return open(path, "r", encoding="utf-8", errors="surrogateescape", newline="\n")
def grep(opts, data, use_file=True):
    cmd = ["grep", "-a", "-E", "-i", *opts] + (["-f", pat_path] if use_file else [])
    p = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if p.returncode > 1: err("private-names pattern check failed")
    return p.stdout.split(b"\n")[:-1]
allow = {re.sub(r"\s+", " ", re.split(r"\s+#", l.strip(), maxsplit=1)[0]).strip().lower()
         for l in (open(allow_path, "r", encoding="utf-8", errors="replace") if allow_path else ()) if l.strip() and not l.lstrip().startswith("#")}
tok_re = lambda vs: re.compile(r"(?<![A-Za-z0-9])(?:" + "|".join(re.escape(v) for v in sorted(vs, key=len, reverse=True)) + r")(?![A-Za-z0-9])", re.IGNORECASE) if vs else None
h = host_name.strip().rstrip(".")
hc = list(dict.fromkeys(c.lower() for c in ([h, h.split(".", 1)[0]] if "." in h else [h]) if len(c) >= 2 and c.lower() not in {"localhost", "localhost.localdomain", "localdomain"} and c.lower() not in allow))
ac = [acct_name.strip().lower()] if len(acct_name.strip()) >= 2 and acct_name.strip().lower() not in allow else []
host_re, acct_re = (tok_re(hc), tok_re(ac)) if full else (None, None)
sl, td = "/", "~"
hr, ur, wr = sl + "home" + sl, sl + "Users" + sl, r"[A-Za-z]:[\\/]+[Uu]sers[\\/]+"
bnd, tail, ends = r"(?:^|(?<![A-Za-z0-9_.~/-])|file://)", r"[^\s\"'`<>)\],;]*", r"(?=$|/|[^A-Za-z0-9._-])"
narrow_h, broad_h, redact_h = [], [], []
if full:
    cl = home_dir.rstrip("/")
    if cl.startswith("/") and len(cl) >= 2:
        narrow_h.append(re.compile(bnd + re.escape(cl) + ends)); redact_h.append(re.compile(bnd + re.escape(cl) + tail))
    if acct_name.strip():
        rts = "|".join([re.escape(hr), re.escape(ur), wr, td])
        narrow_h.append(re.compile(bnd + r"(?:" + rts + r")" + re.escape(acct_name.strip()) + r"(?![A-Za-z0-9._-])"))
        redact_h.append(re.compile(bnd + r"(?:" + rts + r")" + re.escape(acct_name.strip()) + tail))
    broad_h = [re.compile(r"(?:^|(?<![A-Za-z0-9_.~/-]))(?:" + re.escape(td + sl) + "|" + re.escape(hr) + "|" + re.escape(ur) + "|" + wr + ")"),
               re.compile(r"file://(?:" + re.escape(hr) + "|" + re.escape(ur) + ")")]
    redact_h += [re.compile(p.pattern + tail) for p in broad_h]
prose_h = broad_h + narrow_h
pats = [l.rstrip("\n") for l in read_lines(pat_path) if l.rstrip("\n")]
def redact(txt):
    cnt, out = collections.Counter(), txt
    for rx in redact_h:
        out, n = rx.subn("[redacted]", out); cnt["home-path"] += n
    data = enc(out)
    norm = data.replace(b"\r", b"\n")
    if grep(["-l"], norm):
        spans = []
        for pat in pats:
            for hit in grep(["-b", "-o", "-e", pat], norm, use_file=False):
                off, found = hit.split(b":", 1)
                if found: spans.append((int(off), int(off) + len(found)))
        merged = []
        for s, e in sorted(spans):
            if merged and s <= merged[-1][1]: merged[-1] = (merged[-1][0], max(merged[-1][1], e))
            else: merged.append((s, e))
        parts, pos = [], 0
        for s, e in merged:
            parts += [data[pos:s], b"[redacted]"]; pos = e; cnt["private-list"] += 1
        out = b"".join(parts + [data[pos:]]).decode("utf-8", errors="surrogateescape")
    for k, rx in (("host-name", host_re), ("account-name", acct_re)):
        if rx:
            out, n = rx.subn("[redacted]", out); cnt[k] += n
    return out, +cnt
if mode == "redact-gh":
    tot, out_a, i, fidx, dd = {}, [], 0, [0], False
    def add_c(c):
        for k, v in c.items(): tot[k] = tot.get(k, 0) + v
    def bval(fl, v):
        if fl != "F": o, c = redact(v); add_c(c); return o
        if v == "-":
            o, c = redact(open(stdin_src, "r", encoding="utf-8", errors="replace").read() if os.path.exists(stdin_src) else ""); add_c(c); open(os.path.join(redact_tmp, "stdin"), "w", encoding="utf-8", errors="surrogateescape").write(o); return "-"
        try: raw = open(v, "r", encoding="utf-8", errors="replace").read()
        except OSError: err("PR body file cannot be read")
        o, c = redact(raw); add_c(c)
        if not c: return v
        fidx[0] += 1; dst = os.path.join(redact_tmp, f"body-{fidx[0]}"); open(dst, "w", encoding="utf-8", errors="surrogateescape").write(o); return dst
    while i < len(extra):
        a = extra[i]
        if dd or a == "--": dd = True; out_a.append(a); i += 1; continue
        if a in ("-t", "--title", "-b", "--body", "-F", "--body-file") and i + 1 < len(extra):
            out_a += [a, bval("F" if a in ("-F", "--body-file") else "t", extra[i + 1])]; i += 2; continue
        if a.startswith(("--title=", "--body=", "--body-file=")):
            k, v = a.split("=", 1); out_a.append(f"{k}={bval('F' if k == '--body-file' else 't', v)}"); i += 1; continue
        m = re.match(r"^(-[dfwe]*)([tbF])(=?)(.*)$", a) if a.startswith("-") and not a.startswith("--") and len(a) > 2 else None
        if m:
            pre, fl, eq, val = m.groups()
            if val: out_a.append(f"{pre}{fl}{eq}{bval(fl, val)}"); i += 1; continue
            if i + 1 < len(extra): out_a += [a, bval(fl, extra[i + 1])]; i += 2; continue
        out_a.append(a); i += 1
    if tot:
        pstr = f"project={proj_lbl}, " if proj_lbl else ""
        sys.stderr.write(f"fm-public-privacy: blanked {sum(tot.values())} private match(es) in PR text ({pstr}{', '.join(f'{k}={tot[k]}' for k in sorted(tot))})\n")
    sys.stdout.buffer.write(("\0".join(out_a) + ("\0" if out_a else "")).encode("utf-8", errors="surrogateescape")); sys.exit(0)
allowed_hashes = set()
if allow_state_path and os.path.exists(allow_state_path):
    try:
        with open(allow_state_path, "r", encoding="utf-8") as af:
            for raw in af:
                raw = raw.strip()
                if not raw: continue
                hval = json.loads(raw).get("hash")
                if isinstance(hval, str) and len(hval) == 64: allowed_hashes.add(hval)
    except (OSError, json.JSONDecodeError):
        err("private-names allow state file cannot be read")
def line_hash(t, txt):
    return hashlib.sha256(enc(f"{'commit-message' if t.startswith('commit:') else t}\0{txt}")).hexdigest()
def is_prose(t): return t.startswith("commit:") or t in ("commit-message", "pr-title", "pr-body", "merge-arguments", "merge-body-file")
names = sorted(set(l.rstrip("\n") for l in read_lines(names_path) if l.rstrip("\n")))
branches = sorted(set(l.strip() for l in read_lines(branches_path) if l.strip())) if full else []
def parse_meta(ml):
    parts = ml.rstrip("\n").split("\t")
    return parts[0], parts[1], (parts[2] if len(parts) > 2 else "")
rows = [(*parse_meta(ml), tl.rstrip("\r\n")) for ml, tl in zip(read_lines(meta_path), read_lines(text_path))]
paths = sorted({t for t, _, _, _ in rows if not is_prose(t)})
subjects = names + branches + paths + [txt for _, _, _, txt in rows]
listed = {subjects[int(hit.split(b":", 1)[0]) - 1] for hit in grep(["-n"], b"".join(enc(v) + b"\n" for v in subjects))}
def kinds_for(txt, shape):
    ks = []
    if full:
        if any(p.search(txt) for p in (prose_h if shape == "prose" else narrow_h)): ks.append("home-path")
        if host_re and host_re.search(txt): ks.append("host-name")
        if acct_re and acct_re.search(txt): ks.append("account-name")
    if txt in listed: ks.append("private-list")
    return ks
findings = {}
def check(txt, shape, t, label, ln):
    ks = kinds_for(txt, shape)
    if not ks: return
    digest = line_hash(t, txt)
    if digest in allowed_hashes: return
    for k in ks: findings.setdefault((label, ln, k if full else ""), (label, ln, k, digest))
for i, nm in enumerate(names, 1): check(nm, "path", "(added-file-name)", "(added-file-name)", str(i))
bad = {p: f"(redacted-file-{i})" for i, p in enumerate(paths, 1) if kinds_for(p, "path")}
for t, ln, com, txt in rows:
    base_lbl = bad.get(t, t)
    lbl = f"{com}:{base_lbl}" if com else base_lbl
    check(txt, "prose" if is_prose(t) else "added", t, lbl, ln)
for i, br in enumerate(branches, 1): check(br, "path", "(branch-name)", "(branch-name)", str(i))
findings = list(findings.values())
if not findings: sys.exit(0)
first_t, first_ln, _, first_digest = findings[0]
def sh_path(p):
    for home in (home_dir, home_dir and os.path.realpath(home_dir)):
        home = home.rstrip("/")
        if home and p.startswith(home + "/"): return '"$HOME"' + shlex.quote(p[len(home):])
    return shlex.quote(p)
allow_hint = f"Use only when the line holds no real private name: FM_PRIVATE_NAMES_ALLOW_STATE={sh_path(os.path.abspath(allow_state_path))} {sh_path(self_bin)} allow {first_digest} --reason \"<why it is not a private name>\"  # {first_t}:{first_ln}\n"
if full:
    cnt = {}
    for _, _, k, _ in findings: cnt[k] = cnt.get(k, 0) + 1
    sys.stderr.buffer.write(f"fm-public-privacy: project={proj_lbl or 'unknown'}{f' hook={hook_lbl}' if hook_lbl else ''} mode={mode_lbl} findings={len(findings)} ({', '.join(f'{k}={cnt[k]}' for k in sorted(cnt))})\n".encode("utf-8", errors="surrogateescape"))
    for t, ln, k, _ in findings: sys.stderr.buffer.write(enc(f"{t}:{ln}: {k}\n"))
    sys.stderr.buffer.write(allow_hint.encode("utf-8", errors="surrogateescape"))
    sys.exit(3)
for t, ln, _, _ in findings: sys.stdout.buffer.write(enc(f"{t}:{ln}\n"))
sys.stdout.buffer.flush()
if mode == "push":
    sys.stderr.buffer.write(b"fm-private-names: push refused: rewrite the unpushed commits to remove the name at each file and line; a fix-up commit still publishes it\n")
sys.stderr.buffer.write(allow_hint.encode("utf-8", errors="surrogateescape"))
sys.stderr.buffer.flush()
sys.exit(3)
PY
case "$py_rc" in
  0) exit 0 ;;
  3) [ "$full_mode" -eq 0 ] || exit 3; exit 1 ;;
  *) exit "$py_rc" ;;
esac
