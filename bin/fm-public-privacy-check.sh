#!/usr/bin/env bash
# fm-public-privacy-check.sh - pre-publish privacy check for public targets.
#
# Checks text before anything is published to a public repository (or one whose
# visibility cannot be established), and serves as the shared backstop invoked
# by bin/fm-pr-check.sh. Reports one line per finding on stdout in the form
# `<target>:<line>: <kind>` and never prints the matched private value. Does not
# rewrite any file or commit.
#
# Each commit in base..HEAD is read by itself as well as the net change, because
# a value added in one commit and removed in a later one is still published with
# the history. Those findings name `commit <sha> <file>:<line>`. Lines that came
# in only by merging base are not reported; lines written in the merge are.
#
# Checked kinds:
#   home-path      home-directory paths. In prose (intent file, commit messages,
#                  PR title and body): tilde-prefixed paths, any path under a
#                  standard OS user-home root, file:// home URIs, and $HOME. In
#                  added lines and file paths: only $HOME and the local account's
#                  own home in its other forms, so generic paths pass there.
#   host-name      this machine's hostname (full and short label before the
#                  first dot, ignoring localhost) at alphanumeric boundaries
#   account-name   this host's local account name at alphanumeric boundaries
#   private-list   exact case-insensitive literal entries (whitespace-collapsed)
#                  from the optional gitignored config/public-privacy-deny
#   copied-intent  a run of 8 or more consecutive words (5 to 7: the whole text)
#                  copied from the brief's `## Captain's intent` subsection (or
#                  legacy `[captain]` lines); not checked on file paths
#
# The path of each file a commit (or the net change) adds or renames to is
# checked too. Such a finding never prints the path: it reads
# `added file path:<n>` or `commit <sha> added file path:<n>`, where <n> counts
# those paths in `git log --name-only --diff-filter=ACR` order.
#
# The only way past a finding is the captain-recorded, gitignored
# config/public-privacy-allow, one exact entry per line, with an optional
# comment starting at whitespace followed by `#`. An entry equal to the local
# account or machine host name clears account-name and host-name hits on it. An
# entry long enough to be a copied run itself also clears copied-intent on added
# lines that hold that exact string (case-insensitive, whitespace-collapsed). It never clears home-path or
# private-list, and never copied-intent in prose.
#
# Usage:
#   fm-public-privacy-check.sh [options]
#
# Options:
#   --repo <dir>              git repository/worktree for base..HEAD commits and
#                             their added lines (default: current directory if in git)
#   --base <ref>              base git ref, preferring origin/<ref> when it
#                             exists (default: origin/HEAD, origin/main,
#                             origin/master, main, or master)
#   --no-git                  skip git base..HEAD commit and diff checks
#   --intent-file <path>      task intent file to check (repeatable)
#   --pr-title <text>         PR title text to check
#   --pr-title-file <path>    file holding the PR title to check
#   --pr-body-file <path>     file holding the PR body to check
#   --pr-commits-json <path>  GitHub API PR commits JSON (including concatenated
#                             paginated arrays) to check commit messages
#   --task <id>               task id (locates data/<id>/brief.md for
#                             copied-intent, warning when there is none)
#   --only <kind>             restrict check to named kind(s) (repeatable)
#   -h, --help                print this usage
#
# Exit codes:
#   0  no findings
#   1  one or more findings reported on stdout
#   2  usage, unreadable input, broken private/allow list, or runtime error
set -eu

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

TMP_DIR=""
FOUND=0
on_exit() {
  local rc=$?
  [ -z "$TMP_DIR" ] || rm -rf -- "$TMP_DIR"
  [ "$rc" = 0 ] || [ "$FOUND" = 1 ] || rc=2
  exit "$rc"
}
trap on_exit EXIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"

REPO=""
BASE_REF=""
NO_GIT=0
PR_TITLE=""
HAS_PR_TITLE=0
PR_TITLE_FILE=""
PR_BODY_FILE=""
PR_COMMITS_JSON=""
BRIEF_PATH=""
TASK_ID=""
PRIVATE_LIST=""
ALLOW_LIST=""

INTENT_FILES=()
ONLY_KINDS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --repo)
      [ "$#" -ge 2 ] || die "--repo requires a directory"
      REPO=$2; shift 2 ;;
    --base)
      [ "$#" -ge 2 ] || die "--base requires a git ref"
      BASE_REF=$2; shift 2 ;;
    --no-git)
      NO_GIT=1; shift ;;
    --intent-file)
      [ "$#" -ge 2 ] || die "--intent-file requires a path"
      INTENT_FILES+=("$2"); shift 2 ;;
    --pr-title)
      [ "$#" -ge 2 ] || die "--pr-title requires text"
      PR_TITLE=$2; HAS_PR_TITLE=1; shift 2 ;;
    --pr-title-file)
      [ "$#" -ge 2 ] || die "--pr-title-file requires a path"
      PR_TITLE_FILE=$2; shift 2 ;;
    --pr-body-file)
      [ "$#" -ge 2 ] || die "--pr-body-file requires a path"
      PR_BODY_FILE=$2; shift 2 ;;
    --pr-commits-json)
      [ "$#" -ge 2 ] || die "--pr-commits-json requires a path"
      PR_COMMITS_JSON=$2; shift 2 ;;
    --task)
      [ "$#" -ge 2 ] || die "--task requires a task id"
      TASK_ID=$2; shift 2 ;;
    --only)
      [ "$#" -ge 2 ] || die "--only requires a finding kind"
      case "$2" in
        home-path|host-name|account-name|private-list|copied-intent) ;;
        *) die "unknown --only kind '$2'" ;;
      esac
      ONLY_KINDS+=("$2"); shift 2 ;;
    --)
      shift; break ;;
    -*)
      die "unknown option: $1" ;;
    *)
      die "unexpected argument: $1" ;;
  esac
done

[ "$#" -eq 0 ] || die "unexpected argument: $1"

command -v python3 >/dev/null 2>&1 || die "python3 is required"

# Validate optional config lists fail-closed if present (including broken symlinks).
default_private="$CONFIG/public-privacy-deny"
if [ -e "$default_private" ] || [ -L "$default_private" ]; then
  { [ -f "$default_private" ] && [ -r "$default_private" ]; } \
    || die "configured public-privacy-deny list is not a readable regular file"
  PRIVATE_LIST=$default_private
fi

default_allow="$CONFIG/public-privacy-allow"
if [ -e "$default_allow" ] || [ -L "$default_allow" ]; then
  { [ -f "$default_allow" ] && [ -r "$default_allow" ]; } \
    || die "configured public-privacy-allow list is not a readable regular file"
  ALLOW_LIST=$default_allow
fi

# Validate explicit file inputs before doing work.
if [ "${#INTENT_FILES[@]}" -gt 0 ]; then
  for f in "${INTENT_FILES[@]}"; do
    { [ -f "$f" ] && [ -r "$f" ]; } || die "intent file is not readable"
  done
fi
if [ -n "$PR_TITLE_FILE" ]; then
  { [ -f "$PR_TITLE_FILE" ] && [ -r "$PR_TITLE_FILE" ]; } || die "PR title file is not readable"
fi
if [ -n "$PR_BODY_FILE" ]; then
  { [ -f "$PR_BODY_FILE" ] && [ -r "$PR_BODY_FILE" ]; } || die "PR body file is not readable"
fi
if [ -n "$PR_COMMITS_JSON" ]; then
  { [ -f "$PR_COMMITS_JSON" ] && [ -r "$PR_COMMITS_JSON" ]; } || die "PR commits JSON file is not readable"
fi

# Locate brief and extract `## Captain's intent` (or legacy `[captain]` lines).
if [ -n "$TASK_ID" ] && [ -f "$DATA/$TASK_ID/brief.md" ] && [ -r "$DATA/$TASK_ID/brief.md" ]; then
  BRIEF_PATH="$DATA/$TASK_ID/brief.md"
elif [ -n "$TASK_ID" ]; then
  echo "warning: no readable brief for the task under this home's data directory; copied-intent was not checked" >&2
fi

extract_legacy_captain_words() {
  printf '%s\n' "$1" | awk '
    {
      scan = $0
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      if (marker_len >= 3) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
        next
      }
      if (fenced || substr(scan, 1, 1) ~ /^[ \t]$/) next
      if (match(scan, /^(\[captain\]|Captain('\''s (words|ask|intent))?:)[[:space:]]*/)) {
        words = substr(scan, RLENGTH + 1)
        if (words ~ /[^[:space:]]/) print words
      }
    }
  '
}

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-privacy-check.XXXXXX")

CAPTAIN_INTENT_FILE="$TMP_DIR/captain-intent.txt"
: > "$CAPTAIN_INTENT_FILE"
if [ -n "$BRIEF_PATH" ]; then
  if fm_brief_task_heading_present "$BRIEF_PATH" "## Captain's intent"; then
    fm_brief_task_heading_body "$BRIEF_PATH" "## Captain's intent" > "$CAPTAIN_INTENT_FILE"
  elif fm_brief_heading_present "$BRIEF_PATH" "## Captain intent authorized for --intent"; then
    fm_brief_heading_body "$BRIEF_PATH" "## Captain intent authorized for --intent" > "$CAPTAIN_INTENT_FILE"
  elif fm_brief_heading_present "$BRIEF_PATH" "# Task"; then
    task_body=$(fm_brief_heading_body "$BRIEF_PATH" "# Task")
    extract_legacy_captain_words "$task_body" > "$CAPTAIN_INTENT_FILE"
  fi
fi

# Resolve git repository and merge-base when git checks are active.
GIT_COMMITS_FILE="$TMP_DIR/git-commits.json"
GIT_DIFF_FILE="$TMP_DIR/git-diff.patch"
GIT_COMMIT_DIFFS_FILE="$TMP_DIR/git-commit-diffs.patch"
GIT_NET_PATHS_FILE="$TMP_DIR/git-net-paths"
GIT_COMMIT_PATHS_FILE="$TMP_DIR/git-commit-paths"
HAS_GIT_INPUT=0

if [ "$NO_GIT" = 0 ]; then
  git_target=${REPO:-.}
  if [ -n "$REPO" ]; then
    [ -d "$REPO" ] || die "--repo directory does not exist"
    git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "--repo is not a git repository"
    HAS_GIT_INPUT=1
  elif git -C "$git_target" rev-parse --git-dir >/dev/null 2>&1; then
    HAS_GIT_INPUT=1
  fi
fi

if [ "$HAS_GIT_INPUT" = 0 ] && [ "${#INTENT_FILES[@]}" -eq 0 ] \
  && [ "$HAS_PR_TITLE" = 0 ] && [ -z "$PR_TITLE_FILE" ] \
  && [ -z "$PR_BODY_FILE" ] && [ -z "$PR_COMMITS_JSON" ]; then
  die "no inputs to check (run inside a git repository or pass --repo, --intent-file, --pr-title, --pr-body-file, or --pr-commits-json)"
fi

if [ "$HAS_GIT_INPUT" = 1 ]; then
  git_target=${REPO:-.}
  head_rev=$(git -C "$git_target" rev-parse --verify --quiet "HEAD^{commit}" 2>/dev/null || true)
  [ -n "$head_rev" ] || die "HEAD could not be resolved"

  base_rev=""
  if [ -n "$BASE_REF" ]; then
    base_rev=$(git -C "$git_target" rev-parse --verify --quiet "refs/remotes/origin/${BASE_REF}^{commit}" 2>/dev/null || true)
    if [ -z "$base_rev" ]; then
      base_rev=$(git -C "$git_target" rev-parse --verify --quiet "${BASE_REF}^{commit}" 2>/dev/null || true)
    fi
    [ -n "$base_rev" ] || die "base ref '$BASE_REF' could not be resolved"
  else
    for cand in refs/remotes/origin/HEAD origin/main origin/master main master; do
      base_rev=$(git -C "$git_target" rev-parse --verify --quiet "${cand}^{commit}" 2>/dev/null || true)
      [ -z "$base_rev" ] || break
    done
    [ -n "$base_rev" ] || die "could not determine base ref; pass --base <ref>"
  fi

  merge_base=$(git -C "$git_target" merge-base "$base_rev" "$head_rev" 2>/dev/null || true)
  [ -n "$merge_base" ] || die "base ref and head ref share no common ancestor"

  # Export the branch's own commits (never base's, even after a merge of base)
  # as NUL-separated records, short sha first.
  git -C "$git_target" log -z --reverse --no-show-signature --format='%h%n%B' "${base_rev}..${head_rev}" > "$GIT_COMMITS_FILE"
  # Each commit's own patch, a merge's as a combined diff against all parents.
  git -C "$git_target" -c core.quotepath=false log -p -c -U0 --text --reverse --no-show-signature --format='fm-commit %h' \
    --no-color --no-ext-diff --no-textconv "${base_rev}..${head_rev}" -- > "$GIT_COMMIT_DIFFS_FILE"
  git -C "$git_target" -c core.quotepath=false diff -U0 --text --no-color --no-ext-diff --no-textconv --diff-filter=AMCR "$merge_base" "$head_rev" -- > "$GIT_DIFF_FILE"
  git -C "$git_target" diff -z --name-only --diff-filter=ACR "$merge_base" "$head_rev" -- > "$GIT_NET_PATHS_FILE"
  git -C "$git_target" log -z -c --reverse --no-show-signature --format='%x01%h' \
    --name-only --diff-filter=ACR "${base_rev}..${head_rev}" -- > "$GIT_COMMIT_PATHS_FILE"
fi

# Gather host and account identity from the host tools on PATH.
HOST_NAME=$(hostname 2>/dev/null || uname -n 2>/dev/null || true)
ACCOUNT_NAME=$(id -un 2>/dev/null || printf '%s' "${USER:-${LOGNAME:-}}")
HOME_DIR=${HOME:-}

# Serialize list arguments into temp files to keep argv/env simple and Bash 3.2 safe.
INTENT_LIST_FILE="$TMP_DIR/intent-files.list"
: > "$INTENT_LIST_FILE"
if [ "${#INTENT_FILES[@]}" -gt 0 ]; then
  for f in "${INTENT_FILES[@]}"; do
    printf '%s\n' "$f" >> "$INTENT_LIST_FILE"
  done
fi

ONLY_KINDS_FILE="$TMP_DIR/only-kinds.list"
: > "$ONLY_KINDS_FILE"
if [ "${#ONLY_KINDS[@]}" -gt 0 ]; then
  for k in "${ONLY_KINDS[@]}"; do
    printf '%s\n' "$k" >> "$ONLY_KINDS_FILE"
  done
fi

PR_TITLE_INLINE_FILE=""
if [ "$HAS_PR_TITLE" = 1 ]; then
  PR_TITLE_INLINE_FILE="$TMP_DIR/pr-title-inline.txt"
  printf '%s\n' "$PR_TITLE" > "$PR_TITLE_INLINE_FILE"
fi

python_rc=0
python3 - \
  "$HOME_DIR" \
  "$HOST_NAME" \
  "$ACCOUNT_NAME" \
  "$PRIVATE_LIST" \
  "$ALLOW_LIST" \
  "$CAPTAIN_INTENT_FILE" \
  "$ONLY_KINDS_FILE" \
  "$INTENT_LIST_FILE" \
  "$PR_TITLE_INLINE_FILE" \
  "$PR_TITLE_FILE" \
  "$PR_BODY_FILE" \
  "$PR_COMMITS_JSON" \
  "$HAS_GIT_INPUT" \
  "$GIT_COMMITS_FILE" \
  "$GIT_DIFF_FILE" \
  "$GIT_COMMIT_DIFFS_FILE" \
  "$GIT_NET_PATHS_FILE" \
  "$GIT_COMMIT_PATHS_FILE" <<'PY' || python_rc=$?
import json
import os
import re
import sys

(
    home_dir,
    host_name,
    account_name,
    private_list_path,
    allow_list_path,
    captain_intent_file,
    only_kinds_file,
    intent_list_file,
    pr_title_inline_file,
    pr_title_file,
    pr_body_file,
    pr_commits_json_path,
    has_git_input_arg,
    git_commits_file,
    git_diff_file,
    git_commit_diffs_file,
    git_net_paths_file,
    git_commit_paths_file,
) = sys.argv[1:]

has_git_input = has_git_input_arg == "1"

ALL_KINDS = ("home-path", "host-name", "account-name", "private-list", "copied-intent")


def read_text(path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()


def read_nonempty_lines(path):
    if not path:
        return []
    return [line for line in read_text(path).splitlines() if line]


only_list = read_nonempty_lines(only_kinds_file)
enabled_kinds = set(only_list) if only_list else set(ALL_KINDS)


def build_home_patterns(home_path, account):
    # Constructed without literal root-path prefixes so the script itself
    # stays clean under its own check. Returns the patterns for prose and the
    # narrower ones for added lines and file paths.
    slash = "/"
    home_root = slash + "home" + slash
    users_root = slash + "Users" + slash
    tilde = "~"
    boundary = r"(?:^|(?<![A-Za-z0-9_.~/-])|file://)"
    windows_root = r"[A-Za-z]:[\\/]+[Uu]sers[\\/]+"
    ends = r"(?=$|/|[^A-Za-z0-9._-])"
    narrow = []
    cleaned = home_path.rstrip("/")
    if cleaned and cleaned.startswith("/") and len(cleaned) >= 2:
        narrow.append(re.compile(boundary + re.escape(cleaned) + ends))
    name = account.strip()
    if name:
        roots = [re.escape(home_root), re.escape(users_root), windows_root, tilde]
        narrow.append(
            re.compile(
                boundary
                + r"(?:"
                + r"|".join(roots)
                + r")"
                + re.escape(name)
                + r"(?![A-Za-z0-9._-])"
            )
        )
    broad = [
        re.compile(
            r"(?:^|(?<![A-Za-z0-9_.~/-]))(?:"
            + re.escape(tilde + slash)
            + r"|"
            + re.escape(home_root)
            + r"|"
            + re.escape(users_root)
            + r"|[A-Za-z]:[\\/][Uu]sers[\\/])"
        ),
        re.compile(
            r"file://(?:"
            + re.escape(home_root)
            + r"|"
            + re.escape(users_root)
            + r")"
        ),
    ]
    return broad + narrow, narrow


def load_private_entries(path):
    entries = []
    if not path:
        return entries
    for raw in read_text(path).splitlines():
        norm = re.sub(r"\s+", " ", raw).strip()
        if not norm or norm.startswith("#"):
            continue
        entries.append(norm.lower())
    return entries


def load_allow_list(path):
    allowed = set()
    if not path:
        return allowed
    for raw in read_text(path).splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        val = re.sub(r"\s+", " ", re.split(r"\s+#", stripped, maxsplit=1)[0]).strip()
        if val:
            allowed.add(val.lower())
    return allowed


def build_host_candidates(raw_host):
    out = []
    h = raw_host.strip().rstrip(".")
    if not h:
        return out
    cands = [h]
    if "." in h:
        cands.append(h.split(".", 1)[0])
    ignored = {"localhost", "localhost.localdomain", "localdomain"}
    seen = set()
    for c in cands:
        low = c.lower()
        if len(low) < 2 or low in ignored or low in seen:
            continue
        seen.add(low)
        out.append(low)
    return out


def build_account_candidates(raw_acct):
    a = raw_acct.strip().lower()
    if len(a) < 2:
        return []
    return [a]


def token_boundary_regex(values):
    if not values:
        return None
    parts = [re.escape(v) for v in sorted(values, key=len, reverse=True)]
    return re.compile(
        r"(?<![A-Za-z0-9])(?:" + "|".join(parts) + r")(?![A-Za-z0-9])",
        re.IGNORECASE,
    )


WORD_RE = re.compile(r"[a-z0-9]+(?:'[a-z0-9]+)*", re.IGNORECASE)


def tokenize_with_lines(lines):
    words = []
    line_nums = []
    for line_no, text in lines:
        for m in WORD_RE.finditer(text):
            words.append(m.group(0).lower())
            line_nums.append(line_no)
    return words, line_nums


prose_home_patterns, content_home_patterns = build_home_patterns(home_dir, account_name)
private_entries = load_private_entries(private_list_path)
allow_from_file = load_allow_list(allow_list_path)

raw_host_cands = build_host_candidates(host_name)
raw_acct_cands = build_account_candidates(account_name)

host_allowed_by_file = [c for c in raw_host_cands if c in allow_from_file]
acct_allowed_by_file = [c for c in raw_acct_cands if c in allow_from_file]
active_host_cands = [c for c in raw_host_cands if c not in allow_from_file]
active_acct_cands = [c for c in raw_acct_cands if c not in allow_from_file]

host_re = token_boundary_regex(active_host_cands)
acct_re = token_boundary_regex(active_acct_cands)
allowed_host_file_re = token_boundary_regex(host_allowed_by_file)
allowed_acct_file_re = token_boundary_regex(acct_allowed_by_file)

# Build copied-intent n-gram index.
intent_text = read_text(captain_intent_file)
intent_words = [m.group(0).lower() for m in WORD_RE.finditer(intent_text)]
copied_k = None
copied_ngrams = set()
if intent_words:
    if len(intent_words) >= 8:
        copied_k = 8
    elif len(intent_words) >= 5:
        copied_k = len(intent_words)
    if copied_k is not None:
        copied_ngrams = {
            tuple(intent_words[i : i + copied_k])
            for i in range(len(intent_words) - copied_k + 1)
        }

# Only an entry long enough to be a copied run by itself clears one: a shorter
# entry, such as an allowed account name, must not split a longer copied run.
allowed_text_re = None
if copied_k is not None:
    allowed_text_re = token_boundary_regex(
        [e for e in allow_from_file if len(WORD_RE.findall(e)) >= copied_k]
    )

findings = []
seen_findings = set()
allow_file_hits = set()


def add_finding(target, line_no, kind):
    if kind not in enabled_kinds:
        return
    key = (target, line_no, kind)
    if key not in seen_findings:
        seen_findings.add(key)
        findings.append(key)


def mask_allowed(line):
    if allowed_text_re is None:
        return line
    return allowed_text_re.sub(" fm_allowed_entry ", re.sub(r"\s+", " ", line))


def check_lines(target, numbered_lines, shape="prose"):
    # shape is "prose", "added" (added diff lines), or "path" (a file path).
    home_patterns = prose_home_patterns if shape == "prose" else content_home_patterns

    # Line-level checks.
    for line_no, raw_line in numbered_lines:
        line = raw_line.rstrip("\r")
        if "home-path" in enabled_kinds:
            for pat in home_patterns:
                if pat.search(line):
                    add_finding(target, line_no, "home-path")
                    break
        if "host-name" in enabled_kinds:
            if host_re is not None and host_re.search(line):
                add_finding(target, line_no, "host-name")
            elif allowed_host_file_re is not None and allowed_host_file_re.search(line):
                allow_file_hits.add("host-name")
        if "account-name" in enabled_kinds:
            if acct_re is not None and acct_re.search(line):
                add_finding(target, line_no, "account-name")
            elif allowed_acct_file_re is not None and allowed_acct_file_re.search(line):
                allow_file_hits.add("account-name")
        if "private-list" in enabled_kinds and private_entries:
            norm = re.sub(r"\s+", " ", line).strip().lower()
            if norm:
                for entry in private_entries:
                    if entry in norm:
                        add_finding(target, line_no, "private-list")
                        break

    # Multi-line wrapped private-list entries.
    if "private-list" in enabled_kinds:
        multi_entries = [e for e in private_entries if " " in e]
        if multi_entries and len(numbered_lines) > 1:
            pieces = []
            spans = []
            pos = 0
            for line_no, raw_line in numbered_lines:
                norm = re.sub(r"\s+", " ", raw_line.rstrip("\r")).strip().lower()
                if not norm:
                    continue
                if pieces:
                    pieces.append(" ")
                    pos += 1
                start = pos
                pieces.append(norm)
                pos += len(norm)
                spans.append((start, pos, line_no))
            joined = "".join(pieces)
            for entry in multi_entries:
                idx = joined.find(entry)
                while idx != -1:
                    for s_start, s_end, s_line in spans:
                        if s_start <= idx < s_end:
                            add_finding(target, s_line, "private-list")
                            break
                    idx = joined.find(entry, idx + 1)

    # Copied consecutive words from ## Captain's intent.
    if (
        "copied-intent" in enabled_kinds
        and shape != "path"
        and copied_k is not None
        and numbered_lines
    ):
        if shape == "added":
            numbered_lines = [(n, mask_allowed(t)) for n, t in numbered_lines]
        words, line_nums = tokenize_with_lines(numbered_lines)
        total = len(words)
        i = 0
        while i <= total - copied_k:
            if tuple(words[i : i + copied_k]) in copied_ngrams:
                add_finding(target, line_nums[i], "copied-intent")
                # Advance past the maximal contiguous copied run.
                j = i + 1
                while j <= total - copied_k and tuple(words[j : j + copied_k]) in copied_ngrams:
                    j += 1
                i = j + copied_k - 1
            else:
                i += 1


def numbered(text):
    return [(idx + 1, line) for idx, line in enumerate(text.splitlines())]


# 1. Intent files.
intent_paths = read_nonempty_lines(intent_list_file)
for idx, path in enumerate(intent_paths):
    label = "intent-file" if len(intent_paths) == 1 else f"intent-file[{idx + 1}]"
    check_lines(label, numbered(read_text(path)))

# 2. PR title.
if pr_title_inline_file:
    check_lines("pr-title", numbered(read_text(pr_title_inline_file)))
if pr_title_file:
    check_lines("pr-title", numbered(read_text(pr_title_file)))

# 3. PR body.
if pr_body_file:
    check_lines("pr-body", numbered(read_text(pr_body_file)))

# 4. PR commits JSON (from GitHub API, including paginated concatenated arrays).
if pr_commits_json_path:
    raw_json = read_text(pr_commits_json_path).strip()
    commits = []
    if raw_json:
        decoder = json.JSONDecoder()
        pos = 0
        length = len(raw_json)
        try:
            while pos < length:
                while pos < length and raw_json[pos].isspace():
                    pos += 1
                if pos >= length:
                    break
                obj, pos = decoder.raw_decode(raw_json, pos)
                if isinstance(obj, list):
                    commits.extend(obj)
                elif isinstance(obj, dict):
                    commits.append(obj)
                else:
                    raise ValueError("unexpected JSON element")
        except ValueError:
            sys.stderr.write("error: could not parse PR commits JSON\n")
            sys.exit(2)
    for item in commits:
        if not isinstance(item, dict):
            continue
        sha = str(item.get("sha") or "unknown")[:7]
        commit_obj = item.get("commit")
        if isinstance(commit_obj, dict) and "message" in commit_obj:
            msg = str(commit_obj.get("message") or "")
        else:
            msg = str(item.get("message") or "")
        check_lines(f"commit {sha}", numbered(msg))

def check_patch(path):
    # Split on LF only and count each hunk's new-file lines from its header, so
    # an added line that itself looks like diff syntax or holds a CR or form
    # feed is still checked in full. A merge's combined hunk has one marker
    # column per parent; only a line new against every parent was written there.
    with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
        patch_lines = fh.read().split("\n")
    commit = ""
    cur_file = ""
    cur_line = 0
    new_left = 0
    parents = 1
    run = []
    hunk_re = re.compile(r"^(@@+) (?:-\d+(?:,\d+)? )+\+(\d+)(?:,(\d+))? @@")

    def flush():
        if run:
            check_lines(f"commit {commit} {cur_file}" if commit else cur_file, run, "added")
            run.clear()

    for raw in patch_lines:
        if new_left > 0:
            marks = raw[:parents]
            if "-" in marks or raw.startswith("\\"):
                continue
            if marks == "+" * parents:
                run.append((cur_line, raw[parents:].replace("\0", "")))
            else:
                flush()
            cur_line += 1
            new_left -= 1
            if new_left == 0:
                flush()
        elif raw.startswith("fm-commit "):
            commit = raw[len("fm-commit ") :].strip()
        elif raw.startswith("+++ "):
            cur_file = raw[4:].strip()
            if cur_file.startswith("b/"):
                cur_file = cur_file[2:]
        else:
            m = hunk_re.match(raw)
            if m:
                parents = len(m.group(1)) - 1
                cur_line = int(m.group(2))
                new_left = int(m.group(3) or 1)


def check_paths(net_file, commit_file):
    for n, name in enumerate(filter(None, read_text(net_file).split("\x00")), 1):
        check_lines("added file path", [(n, name)], "path")
    commit, n = "", 0
    for token in read_text(commit_file).split("\x00"):
        if token.startswith("\x01"):
            commit, n = token[1:].strip(), 0
            continue
        name = token[1:] if token.startswith("\n") else token
        if name:
            n += 1
            check_lines(f"commit {commit} added file path", [(n, name)], "path")


# 5. Git base..HEAD commit messages, added lines, and added file paths.
if has_git_input:
    raw_commits = read_text(git_commits_file)
    for record in raw_commits.split("\x00"):
        if not record:
            continue
        short_sha, _, msg = record.partition("\n")
        short_sha = short_sha.strip()
        if short_sha:
            check_lines(f"commit {short_sha}", numbered(msg))

    # Net diff first: it also joins text that several commits wrapped together.
    check_patch(git_diff_file)
    # Then every commit on its own, so a value a later commit removed is found.
    check_patch(git_commit_diffs_file)
    check_paths(git_net_paths_file, git_commit_paths_file)

for kind in sorted(allow_file_hits):
    sys.stderr.write(
        f"public-privacy: allowed ordinary-word match via allow-list (kind={kind})\n"
    )


def safe_label(target):
    # A changed file's own path can hold a private value; never print it.
    owner = re.match(r"commit [0-9a-f]+(?: |$)", target)
    if owner:
        prefix, target = owner.group(0), target[owner.end() :]
        return prefix + safe_label(target) if target else prefix
    folded = re.sub(r"\s+", " ", target).lower()
    if (
        any(rx is not None and rx.search(target) for rx in (host_re, acct_re))
        or any(entry in folded for entry in private_entries)
    ):
        return "changed file (path withheld: it holds a private value)"
    return target


for target, line_no, kind in findings:
    target = safe_label(target)
    sys.stdout.write(f"{target}:{line_no}: {kind}\n")

sys.exit(3 if findings else 0)
PY
case "$python_rc" in
  0) ;;
  3) FOUND=1; exit 1 ;;
  *) die "the privacy check failed to run" ;;
esac
