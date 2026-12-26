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
#        fm-private-names.sh --redact | --redact-gh <tmp-dir> [--project <name>] [--] <gh-args...>
#        fm-private-names.sh allow <label>:<line> --reason "<why>" [--repo <dir>] [--file <path>] [--pr <url>] [--task <id>] [--text <line>]
#        fm-private-names.sh --list-configured | -h | --help
# --full also checks home paths, host/account names (config/public-privacy-allow
# clears host/account), and branch names, exiting 3 on findings. Real binary
# payloads (NUL bytes) are skipped. When bin/fm-public-privacy.sh is installed,
# a missing/empty/unreadable list refuses on public/unknown targets in every mode.
# allow records a SHA-256 hash of (normalized label, exact line text) with reason,
# UTC time, and task in one machine-wide private state file (state/private-names-allow.jsonl,
# mode 0600), never storing the line text or any list entry; every stop reads it.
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
SCRIPT_SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
HOOK_CFG="$(git config --global --get hook.fm-public-privacy.config </dev/null 2>/dev/null || true)"
CONFIG="${FM_CONFIG_OVERRIDE:-}"
if [ -z "$CONFIG" ]; then
  if [ -e "$FM_HOME/config/private-names-list" ]; then CONFIG="$FM_HOME/config"
  else CONFIG="${HOOK_CFG:-$FM_HOME/config}"; fi
fi
if [ -n "${FM_PRIVATE_NAMES_ALLOW_STATE:-}" ]; then
  ALLOW_STATE_FILE="$FM_PRIVATE_NAMES_ALLOW_STATE"
else
  ALLOW_STATE_DIR="${HOOK_CFG:+$(dirname "$HOOK_CFG")/state}"
  [ -n "$ALLOW_STATE_DIR" ] || ALLOW_STATE_DIR="${FM_STATE_OVERRIDE:-}"
  [ -n "$ALLOW_STATE_DIR" ] || { case "$CONFIG" in */config) ALLOW_STATE_DIR="${CONFIG%/config}/state" ;; *) ALLOW_STATE_DIR="$FM_HOME/state" ;; esac; }
  ALLOW_STATE_FILE="$ALLOW_STATE_DIR/private-names-allow.jsonl"
fi
CONFIG_FILE="$CONFIG/private-names-list"
ALLOW_FILE="$CONFIG/public-privacy-allow"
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

strip_binary_sections() {  # <repo-or-empty> <in-patch> <out-patch>
  [ -s "$2" ] || { : > "$3"; return 0; }
  python3 - "$1" "$2" "$3" <<'PY'
import re, subprocess, sys
repo, src, dst = sys.argv[1:4]
secs = [s for s in re.split(rb"(?m)^(?=diff --git |From [0-9a-f]{40} )", open(src, "rb").read()) if s]
idx_oid = lambda s: (m.group(1).decode("ascii") if (m := re.search(rb"(?m)^index [0-9a-f]+\.\.([0-9a-f]+)", s)) and set(m.group(1)) != {ord("0")} else "")
need = sorted({o for s in secs if not s.startswith(b"From ") and b"\x00" not in s and (o := idx_oid(s))}) if repo else []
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
    if not s.startswith(b"From ") and (b"\x00" in s or bcache.get(idx_oid(s), False)) else s for s in secs))
PY
}

if [ "${1:-}" = allow ]; then
  shift
  for _a in "$@"; do [ "$_a" != -h ] && [ "$_a" != --help ] || { usage; exit 0; }; done
  python3 - "$ALLOW_STATE_FILE" "${FM_TASK_ID:-}" "$@" <<'PY'
import argparse, hashlib, json, os, subprocess, sys, time
state_file, default_task = sys.argv[1], sys.argv[2]
def err(msg, rc=1): sys.stderr.write(f"fm-private-names: {msg}\n"); sys.exit(rc)
ap = argparse.ArgumentParser(add_help=False)
ap.add_argument("target", nargs="?")
ap.add_argument("--reason", default=""); ap.add_argument("--repo", default="."); ap.add_argument("--file", dest="src_file", default="")
ap.add_argument("--pr", dest="pr_url", default=""); ap.add_argument("--task", default=default_task); ap.add_argument("--text", default=None)
ns, extra = ap.parse_known_args(sys.argv[3:])
if extra or not ns.target: err('usage: fm-private-names.sh allow <file>:<line> --reason "<why it is not a private name>"', 2)
if not ns.reason.strip(): err('allow requires --reason "<why it is not a private name>"', 2)
target, reason, repo, src_file, pr_url, task, has_text, direct_text = ns.target, ns.reason, ns.repo, ns.src_file, ns.pr_url, ns.task, ns.text is not None, ns.text or ""
if ":" not in target: err("allow target must be <file>:<line>", 2)
label, lno_s = target.rsplit(":", 1)
if not label or not lno_s.isdigit() or int(lno_s) < 1 or label in ("(added-file-name)", "(branch-name)", "(redacted-file)"):
    err("allow target must be a concrete <label>:<line> with line >= 1", 2)
lno = int(lno_s)
def pick(raw, desc):
    lines = [l.rstrip("\r") for l in raw.split("\n")]
    if raw.endswith("\n"): lines.pop()
    if lno > len(lines): err(f"line {lno} out of range for {desc}")
    return lines[lno - 1]
def run_out(cmd, cwd=None):
    p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return p.stdout.decode("utf-8", errors="surrogateescape") if p.returncode == 0 else None
def read_f(p):
    try: return open(p, "r", encoding="utf-8", errors="surrogateescape").read()
    except OSError: err(f"cannot read {p}")
norm_lbl = lambda t: "commit-message" if (t == "commit-message" or t.startswith("commit:")) else (t[2:] if t.startswith("./") else t)
if has_text: line_txt, key_lbl = direct_text.rstrip("\r\n"), norm_lbl(label)
elif src_file: line_txt, key_lbl = pick(read_f(src_file), src_file), norm_lbl(label)
elif label.startswith("commit:"):
    raw = run_out(["git", "-C", repo, "log", "-1", "--format=%B", label.split(":", 1)[1]])
    line_txt, key_lbl = pick(raw if raw is not None else err(f"cannot read commit message for {label}"), label), "commit-message"
elif label == "commit-message":
    gp = (run_out(["git", "-C", repo, "rev-parse", "--git-path", "COMMIT_EDITMSG"]) or "").strip()
    cmsg = os.path.join(repo, gp) if gp and not os.path.isabs(gp) else gp
    raw = read_f(cmsg) if cmsg and os.path.isfile(cmsg) else run_out(["git", "-C", repo, "log", "-1", "--format=%B", "HEAD"])
    line_txt, key_lbl = pick(raw if raw is not None else err("cannot read commit message; pass --file <path> or --text <line>"), label), "commit-message"
elif label in ("pr-title", "pr-body"):
    raw_j = run_out(["gh", "pr", "view"] + ([pr_url] if pr_url else []) + ["--json", "title,body"], cwd=None if pr_url else repo)
    if raw_j is None: err(f"cannot read {label}; pass --pr <url>, --file <path>, or --text <line>")
    try: data = json.loads(raw_j)
    except json.JSONDecodeError: err(f"cannot parse PR metadata for {label}")
    line_txt, key_lbl = pick(data.get("title" if label == "pr-title" else "body") or "", label), label
elif label in ("merge-arguments", "merge-body-file"): err(f"{label} requires --file <path> or --text <line>", 2)
else:
    top = (run_out(["git", "-C", repo, "rev-parse", "--show-toplevel"]) or "").strip()
    cands = [label] if os.path.isabs(label) else ([os.path.join(repo, label)] + ([os.path.join(top, label)] if top else []))
    fpath = next((p for p in cands if os.path.isfile(p)), "")
    if fpath:
        raw, rel = read_f(fpath), (os.path.relpath(os.path.realpath(fpath), os.path.realpath(top)) if top else "")
        key_lbl = rel.replace(os.sep, "/") if rel and not rel.startswith("../") and rel != ".." else norm_lbl(label)
    elif top:
        key_lbl = norm_lbl(label)
        raw = run_out(["git", "-C", top, "show", f":{key_lbl}"]) or run_out(["git", "-C", top, "show", f"HEAD:{key_lbl}"])
        if raw is None: err(f"cannot read {label}")
    else: err(f"cannot read {label}")
    line_txt = pick(raw, label)
digest = hashlib.sha256(f"{key_lbl}\0{line_txt}".encode("utf-8", errors="surrogateescape")).hexdigest()
os.makedirs(os.path.dirname(os.path.abspath(state_file)), exist_ok=True)
fd = os.open(state_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
try:
    os.fchmod(fd, 0o600)
    rec = {"hash": digest, "reason": reason.strip(), "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "task": task or "unknown"}
    os.write(fd, (json.dumps(rec, separators=(",", ":")) + "\n").encode("utf-8"))
finally: os.close(fd)
print(f"fm-private-names: allowed {label}:{lno} (hash {digest[:12]})")
PY
  exit $?
fi

mode='git' force_public=0 quiet_no_list=0 full_mode=0 commits_file='' provider='' project_label='' hook_label='' mode_label='enforce' redact_tmp='' pr_url_hint=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --public) force_public=1; shift ;;
    --full) full_mode=1; shift ;; --project) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; project_label=$2; shift 2 ;;
    --hook) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; hook_label=$2; shift 2 ;; --mode) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; mode_label=$2; shift 2 ;;
    --pr-url) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; pr_url_hint=$2; shift 2 ;;
    --quiet-no-list) quiet_no_list=1; shift ;;
    --diff) mode='diff'; shift ;;
    --commits-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; commits_file=$2; shift 2 ;;
    --pre-push) mode='push'; shift ;; --pre-commit) mode='pre-commit'; shift ;; --commit-msg) mode='commit-msg'; shift ;;
    --redact) mode='redact'; shift ;; --redact-gh) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; mode='redact-gh'; redact_tmp=$2; shift 2 ;;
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
  diff|redact) [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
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
  [ "$mode" != redact ] || cat
  [ "$mode" != redact-gh ] || printf '%s\0' "$@"
  exit 0
fi
[ -f "$LIST_PATH" ] && [ -r "$LIST_PATH" ] || die "configured private-names list cannot be read"
allow_path=''
if [ -e "$ALLOW_FILE" ] || [ -L "$ALLOW_FILE" ]; then { [ -f "$ALLOW_FILE" ] && [ -r "$ALLOW_FILE" ]; } || die "configured public-privacy-allow list cannot be read"; allow_path=$ALLOW_FILE; fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-private-names.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT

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
  { printf '\001commit-message\n'; cat -- "$msg_file"; } | parse_commits "$tmp/meta" "$tmp/text" || exit 1
elif [ "$mode" = redact ]; then
  cat > "$tmp/in"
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
  "${changes[@]}" -p -U0 --inter-hunk-context=0 --no-color --no-ext-diff --no-textconv --text \
    --no-relative --src-prefix=a/ --dst-prefix=b/ "${revs[@]}" > "$tmp/patch.raw" || die "cannot read the commits"
  strip_binary_sections "$repo" "$tmp/patch.raw" "$tmp/patch"
  parse_diff "$tmp/meta" "$tmp/text" /dev/null < "$tmp/patch" || die "cannot read a changed path in the diff"
  "${log[@]}" --format='%x01commit:%h%n%B' "${revs[@]}" > "$tmp/messages" || die "cannot read the commit messages"
  parse_commits "$tmp/meta" "$tmp/text" < "$tmp/messages" || exit 1
fi

HOST_NAME=$(hostname 2>/dev/null || uname -n 2>/dev/null || true)
ACCOUNT_NAME=$(id -un 2>/dev/null || printf '%s' "${USER:-${LOGNAME:-}}")
py_rc=0
python3 - "$mode" "$full_mode" "$REQUIRE_LIST" "$LIST_PATH" "$allow_path" "${HOME:-}" "$HOST_NAME" "$ACCOUNT_NAME" \
  "$tmp/meta" "$tmp/text" "$tmp/names" "$tmp/branches" "$project_label" "$hook_label" "$mode_label" "$redact_tmp" "$tmp/in" \
  "$ALLOW_STATE_FILE" "$SCRIPT_SELF" "$pr_url_hint" "$@" <<'PY' || py_rc=$?
import hashlib, json, os, re, shlex, sys
(mode, full_arg, req_arg, list_path, allow_path, home_dir, host_name, acct_name,
 meta_path, text_path, names_path, branches_path, proj_lbl, hook_lbl, mode_lbl, redact_tmp, stdin_src,
 allow_state_path, self_bin, pr_url_hint) = sys.argv[1:21]
extra, full = sys.argv[21:], (full_arg == "1" or mode in ("redact", "redact-gh"))
def err(msg): sys.stderr.write(f"fm-private-names: {msg}\n"); sys.exit(1)
entries = [l.rstrip("\r\n") for l in open(list_path, "r", encoding="utf-8", errors="replace") if l.strip() and not l.lstrip().startswith("#")]
if not entries:
    if req_arg == "1": err("configured private-names list is empty; refusing to publish to a public project")
    if mode == "redact": sys.stdout.write(open(stdin_src, "r", encoding="utf-8", errors="replace").read() if os.path.exists(stdin_src) else "")
    elif mode == "redact-gh": sys.stdout.write("\0".join(extra) + ("\0" if extra else ""))
    sys.exit(0)
try: priv_res = [re.compile(p, re.IGNORECASE) for p in entries]
except re.error: err("configured private-names list has an invalid pattern")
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
def redact(txt):
    cnt, out = {}, txt
    for k, rxs in (("home-path", redact_h), ("private-list", priv_res), ("host-name", [host_re] if host_re else []), ("account-name", [acct_re] if acct_re else [])):
        for rx in rxs:
            out, n = rx.subn("[redacted]", out)
            if n: cnt[k] = cnt.get(k, 0) + n
    return out, cnt
if mode == "redact":
    out, cnt = redact(open(stdin_src, "r", encoding="utf-8", errors="replace").read() if os.path.exists(stdin_src) else "")
    sys.stdout.buffer.write(out.encode("utf-8", errors="surrogateescape"))
    if cnt: sys.stderr.write(f"fm-public-privacy: blanked {sum(cnt.values())} private match(es) ({', '.join(f'{k}={cnt[k]}' for k in sorted(cnt))})\n")
    sys.exit(0)
if mode == "redact-gh":
    tot, out_a, i, fidx, dd = {}, [], 0, [0], False
    def add_c(c):
        for k, v in c.items(): tot[k] = tot.get(k, 0) + v
    def bval(fl, v):
        if fl != "F": o, c = redact(v); add_c(c); return o
        if v == "-":
            o, c = redact(open(stdin_src, "r", encoding="utf-8", errors="replace").read() if os.path.exists(stdin_src) else ""); add_c(c); open(os.path.join(redact_tmp, "stdin"), "w", encoding="utf-8").write(o); return "-"
        try: raw = open(v, "r", encoding="utf-8", errors="replace").read()
        except OSError: err("PR body file cannot be read")
        o, c = redact(raw); add_c(c)
        if not c: return v
        fidx[0] += 1; dst = os.path.join(redact_tmp, f"body-{fidx[0]}"); open(dst, "w", encoding="utf-8").write(o); return dst
    while i < len(extra):
        a = extra[i]
        if dd or a == "--": dd = True; out_a.append(a); i += 1; continue
        if a in ("-t", "--title", "-b", "--body", "-F", "--body-file") and i + 1 < len(extra):
            out_a += [a, bval("F" if a in ("-F", "--body-file") else "t", extra[i + 1])]; i += 2; continue
        if a.startswith(("--title=", "--body=", "--body-file=")):
            k, v = a.split("=", 1); out_a.append(f"{k}={bval('F' if k == '--body-file' else 't', v)}"); i += 1; continue
        m = re.match(r"^(-[A-Za-z]*?)([tbF])(=?)(.*)$", a) if a.startswith("-") and not a.startswith("--") and len(a) > 2 else None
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
    nl = "commit-message" if (t == "commit-message" or t.startswith("commit:")) else (t[2:] if t.startswith("./") else t)
    return hashlib.sha256(f"{nl}\0{txt}".encode("utf-8", errors="surrogateescape")).hexdigest()
def kinds_for(txt, shape):
    ks = []
    if full:
        if any(p.search(txt) for p in (prose_h if shape == "prose" else narrow_h)): ks.append("home-path")
        if host_re and host_re.search(txt): ks.append("host-name")
        if acct_re and acct_re.search(txt): ks.append("account-name")
    if any(p.search(txt) for p in priv_res): ks.append("private-list")
    return ks
findings, seen, bad = [], set(), set()
def add(t, ln, k):
    key = (t, ln, k) if full else (t, ln, "")
    if key not in seen: seen.add(key); findings.append((t, ln, k))
for nm in sorted(set(l.rstrip("\n") for l in open(names_path, "r", encoding="utf-8", errors="surrogateescape") if l.rstrip("\n"))):
    if ks := kinds_for(nm, "path"):
        bad.add(nm)
        for k in ks: add("(added-file-name)", "0", k)
with open(meta_path, "r", encoding="utf-8", errors="surrogateescape") as fm, open(text_path, "r", encoding="utf-8", errors="surrogateescape") as ft:
    for ml, tl in zip(fm, ft):
        t, _, ln = ml.rstrip("\n").partition("\t")
        line_txt = tl.rstrip("\r\n")
        ks = kinds_for(line_txt, "prose" if t.startswith(("commit:", "commit-message", "pr-", "merge-")) else "added")
        if ks and line_hash(t, line_txt) not in allowed_hashes:
            for k in ks: add(t, ln, k)
if full:
    for br in sorted(set(l.strip() for l in open(branches_path, "r", encoding="utf-8", errors="surrogateescape") if l.strip())):
        for k in kinds_for(br, "path"): add("(branch-name)", "0", k)
if not findings: sys.exit(0)
for t, _, _ in findings:
    if t not in ("(added-file-name)", "(branch-name)") and not t.startswith(("commit:", "commit-message", "pr-", "merge-")) and kinds_for(t, "path"): bad.add(t)
first_t = next((f"{t}:{ln}" for t, ln, _ in findings if t not in bad and t not in ("(added-file-name)", "(branch-name)") and ln != "0"), "<file>:<line>")
pr_opt = f" --pr {shlex.quote(pr_url_hint)}" if pr_url_hint and first_t.startswith(("pr-title:", "pr-body:")) else ""
allow_hint = f"Use only when the line holds no real private name: {shlex.quote(self_bin)} allow {shlex.quote(first_t)}{pr_opt} --reason \"<why it is not a private name>\"\n"
if full:
    cnt = {}
    for _, _, k in findings: cnt[k] = cnt.get(k, 0) + 1
    sys.stderr.buffer.write(f"fm-public-privacy: project={proj_lbl or 'unknown'}{f' hook={hook_lbl}' if hook_lbl else ''} mode={mode_lbl} findings={len(findings)} ({', '.join(f'{k}={cnt[k]}' for k in sorted(cnt))})\n".encode("utf-8", errors="surrogateescape"))
    for t, ln, k in findings: sys.stderr.buffer.write(f"{'(redacted-file)' if t in bad else t}:{ln}: {k}\n".encode("utf-8", errors="surrogateescape"))
    sys.stderr.buffer.write(allow_hint.encode("utf-8", errors="surrogateescape"))
    sys.exit(3)
for t, ln, _ in findings: sys.stdout.buffer.write(f"{'(redacted-file)' if t in bad else t}:{ln}\n".encode("utf-8", errors="surrogateescape"))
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
