#!/usr/bin/env bash
# fm-gate-skip.sh - decide whether a small, safe change in an opted-in project
# may skip the no-mistakes pipeline gate, and log every skip for audit.
#
# Usage:
#   fm-gate-skip.sh check [--project <name>] [--task <id>] [--repo <dir>]
#                         [--base-branch <branch>] [--pr-url <url>]
#   fm-gate-skip.sh record-pr --head <sha> --pr-url <url> [--task <id>]
#   fm-gate-skip.sh list
#
# `check` prints one verdict line on stdout:
#   gate-skip: skip project=<p> task=<t> head=<sha> production_lines=<n>
#   gate-skip: no reason=<reason>
# Exit status: 0 when skip is allowed (and logged), 1 when the normal gate must
# run (including any missing, unreadable, or unwritable prerequisite), 2 on usage
# error.
#
# Skip is allowed ONLY when ALL of these hold (anything missing or unreadable
# falls back to the normal gate):
#   1. The project is listed in the home's config/gate-skip-projects (one
#      registered project name per line; absent means no skips anywhere).
#      When --project is omitted, project= is read from state/<task>.meta.
#   2. `no-mistakes axi triage` reports structured `production_lines` <= 100.
#   3. Triage reports no risk path (`tier` is valid and not `RISK`, no
#      `risk_paths[N]` with N > 0, and no `risk-path-in-small-change` note).
#   4. No dependency manifest or lockfile changed, and triage `gate` is `skip`
#      or `review` (not `run`).
#   5. No conflict with the base, an open PR, or a branch in validation
#      (`conflicts:` is `none...`), and if `verdict: stop`, every stop rule is
#      one of the run-limiting/bundling rules (`small-change-with-sibling`,
#      `held-sibling`, `third-branch`, `one-per-repo`, `one-per-repository`);
#      any other or unknown stop rule blocks the skip.
#   6. No workflow under <repo>/.github/workflows/ uses `require-no-mistakes`.
#   7. Both `commands.test` and `commands.lint` from `.no-mistakes.yaml` as
#      committed on the default/base branch exist and pass on the clean
#      committed HEAD.
#   8. `bin/fm-private-names.sh` reports no private-names matches (and no
#      unreadable configured list) for `<merge-base>..<HEAD>` on a public repo.
#   9. One JSON line is appended to state/gate-skips.jsonl (refusing symlinks);
#      if the log line cannot be written, skip is refused.
#
# `record-pr` updates the matching skip entry in state/gate-skips.jsonl with
# the opened PR URL so the audit log retains one JSON line per skip.
# `list` prints state/gate-skips.jsonl for audit (silent exit 0 when absent).
#
# Environment: FM_HOME, FM_ROOT_OVERRIDE, FM_CONFIG_OVERRIDE, FM_STATE_OVERRIDE
# resolve the home's config/ and state/. FM_GATE_SKIP_TRIAGE_BIN overrides the
# `no-mistakes` executable (tests).
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ALLOWLIST="$CONFIG/gate-skip-projects"
LOG_FILE="$STATE/gate-skips.jsonl"
LOG_LOCK="$STATE/.gate-skips.lock"
MAX_PRODUCTION_LINES=100

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

deny() {
  printf 'gate-skip: no reason=%s\n' "$1"
  exit 1
}

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

is_uint() {
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

project_listed() {  # <project>
  local want=$1 line
  [ -n "$want" ] && [ -f "$ALLOWLIST" ] && [ -r "$ALLOWLIST" ] && [ ! -L "$ALLOWLIST" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(trim "$line")
    [ -n "$line" ] || continue
    [ "$line" = "$want" ] && return 0
  done < "$ALLOWLIST"
  return 1
}

# Read project= from state/<task>.meta when --project was omitted.
project_from_meta() {  # <task>
  local task=$1 meta
  [ -n "$task" ] || return 1
  meta="$STATE/$task.meta"
  [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ] || return 1
  local project
  project=$(awk -F '=' '$1 == "project" { sub(/^[^=]*=/, ""); print; exit }' "$meta")
  project=${project%/}
  printf '%s\n' "${project##*/}"
}

is_dep_file() {  # <repo-relative-path>
  local base=${1##*/}
  case "$1" in requirements/*.txt|*/requirements/*.txt) return 0 ;; esac
  case "$base" in
    package.json|package-lock.json|npm-shrinkwrap.json|yarn.lock|pnpm-lock.yaml|bun.lock|bun.lockb|\
    go.mod|go.sum|go.work|go.work.sum|\
    Cargo.toml|Cargo.lock|\
    pyproject.toml|poetry.lock|uv.lock|Pipfile|Pipfile.lock|pdm.lock|setup.py|setup.cfg|*requirements*.txt|\
    Gemfile|Gemfile.lock|\
    composer.json|composer.lock|\
    pom.xml|build.gradle|build.gradle.kts|gradle.lockfile|*.versions.toml|\
    pnpm-workspace.yaml|Directory.Build.props|\
    Podfile|Podfile.lock|Package.swift|Package.resolved|\
    mix.exs|mix.lock|\
    flake.nix|flake.lock|\
    deno.json|deno.jsonc|deno.lock|\
    pubspec.yaml|pubspec.lock|\
    Directory.Packages.props|packages.config|packages.lock.json|*.csproj|*.fsproj|*.vbproj|\
    cpanfile|cabal.project|*.cabal|stack.yaml|vcpkg.json|conanfile.txt|conanfile.py|\
    MODULE.bazel|WORKSPACE|WORKSPACE.bazel|*.lock)
      return 0 ;;
  esac
  return 1
}

resolve_base_ref() {  # <repo> <base-branch-or-empty>
  local repo=$1 base=$2 sym ref
  if [ -n "$base" ]; then
    for ref in "refs/remotes/origin/$base" "origin/$base" "$base"; do
      if git -C "$repo" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1; then
        printf '%s\n' "$ref"
        return 0
      fi
    done
    return 1
  fi
  sym=$(git -C "$repo" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || sym=''
  if [ -n "$sym" ] && git -C "$repo" rev-parse --verify --quiet "$sym^{commit}" >/dev/null 2>&1; then
    printf '%s\n' "$sym"
    return 0
  fi
  for ref in refs/remotes/origin/main refs/remotes/origin/master refs/heads/main refs/heads/master; do
    if git -C "$repo" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$ref"
      return 0
    fi
  done
  return 1
}

# Extract commands.<key> from YAML on stdin (top-level `commands:` mapping).
extract_nm_command() {  # <key>
  awk -v key="$1" '
    BEGIN { in_cmd = 0; found = 0 }
    /^[^[:space:]#]/ {
      in_cmd = ($0 ~ /^commands:[[:space:]]*(#.*)?$/) ? 1 : 0
      next
    }
    !in_cmd { next }
    /^[[:space:]]*(#.*)?$/ { next }
    {
      if (match($0, "^[[:space:]]+" key ":[[:space:]]*")) {
        val = substr($0, RSTART + RLENGTH)
        sub(/[[:space:]]+$/, "", val)
        first = substr(val, 1, 1)
        if (first == "\047") {
          out = ""; i = 2; len = length(val); closed = 0
          while (i <= len) {
            c = substr(val, i, 1)
            if (c == "\047") {
              if (i < len && substr(val, i + 1, 1) == "\047") { out = out "\047"; i += 2; continue }
              closed = 1; break
            }
            out = out c; i++
          }
          if (closed && out != "") { print out; found = 1; exit 0 }
        } else if (first == "\"") {
          out = ""; i = 2; len = length(val); closed = 0
          while (i <= len) {
            c = substr(val, i, 1)
            if (c == "\\" && i < len) {
              n = substr(val, i + 1, 1)
              if (n == "\"" || n == "\\") { out = out n; i += 2; continue }
              out = out "\\" n; i += 2; continue
            }
            if (c == "\"") { closed = 1; break }
            out = out c; i++
          }
          if (closed && out != "") { print out; found = 1; exit 0 }
        } else {
          sub(/[[:space:]]+#.*$/, "", val)
          sub(/[[:space:]]+$/, "", val)
          if (val != "" && val != "|" && val != ">" && val != "|-" && val != ">-") {
            print val; found = 1; exit 0
          }
        }
      }
    }
    END { exit (found ? 0 : 1) }
  '
}

# Parse structured TOON fields from `no-mistakes axi triage` on stdin.
# Prints tab-separated key=value summary lines:
#   verdict, tier, gate, production_lines, branch, risk_path (0|1),
#   conflicts_state (none|present|missing), stop_rule:<rule> (one per rule),
#   stops_seen (0|1)
parse_triage_toon() {
  awk '
    function unquote(s) {
      sub(/^[[:space:]]+/, "", s)
      sub(/[[:space:]]+$/, "", s)
      if (length(s) >= 2 && substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") {
        s = substr(s, 2, length(s) - 2)
      }
      return s
    }
    BEGIN {
      sec = ""
      verdict = ""; tier = ""; gate = ""; prod_lines = ""; branch = ""
      risk_path = 0; conflicts_state = "missing"; stops_seen = 0; stop_n = 0
    }
    /^[^[:space:]]/ {
      sec = ""
      if ($0 ~ /^triage:[[:space:]]*$/) { sec = "triage"; next }
      if ($0 ~ /^verdict:[[:space:]]*/) {
        v = $0; sub(/^verdict:[[:space:]]*/, "", v); verdict = unquote(v); next
      }
      if ($0 ~ /^conflicts:[[:space:]]*/) {
        v = $0; sub(/^conflicts:[[:space:]]*/, "", v); v = unquote(v)
        conflicts_state = (v ~ /^none($|[[:space:]\(])/) ? "none" : "present"
        next
      }
      if ($0 ~ /^conflicts\[[0-9]+\]/) {
        v = $0; sub(/^conflicts\[/, "", v); sub(/\].*$/, "", v)
        conflicts_state = ((v + 0) > 0) ? "present" : "none"
        sec = "conflicts"; next
      }
      if ($0 ~ /^stops\[[0-9]+\]/) {
        stops_seen = 1; sec = "stops"; next
      }
      if ($0 ~ /^notes(\[[0-9]+\])?:/) {
        if (index($0, "risk-path-in-small-change") > 0) risk_path = 1
        sec = "notes"; next
      }
      next
    }
    sec == "triage" {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line ~ /^branch:[[:space:]]*/) {
        sub(/^branch:[[:space:]]*/, "", line); branch = unquote(line); next
      }
      if (line ~ /^tier:[[:space:]]*/) {
        sub(/^tier:[[:space:]]*/, "", line); tier = unquote(line); next
      }
      if (line ~ /^gate:[[:space:]]*/) {
        sub(/^gate:[[:space:]]*/, "", line); gate = unquote(line); next
      }
      if (line ~ /^production_lines:[[:space:]]*/) {
        sub(/^production_lines:[[:space:]]*/, "", line); prod_lines = unquote(line); next
      }
      if (line ~ /^risk_paths\[[0-9]+\]:/) {
        v = line; sub(/^risk_paths\[/, "", v); sub(/\].*$/, "", v)
        if ((v + 0) > 0) risk_path = 1
        next
      }
      if (line ~ /^risk_paths:[[:space:]]*/) {
        sub(/^risk_paths:[[:space:]]*/, "", line); line = unquote(line)
        if (line != "" && line != "[]" && line != "none") risk_path = 1
        next
      }
      next
    }
    sec == "stops" {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line == "") next
      sub(/,.*$/, "", line)
      line = unquote(line)
      if (line != "") { stop_n++; stop_rules[stop_n] = line }
      next
    }
    sec == "notes" {
      if (index($0, "risk-path-in-small-change") > 0) risk_path = 1
      next
    }
    END {
      printf "verdict\t%s\n", verdict
      printf "tier\t%s\n", tier
      printf "gate\t%s\n", gate
      printf "production_lines\t%s\n", prod_lines
      printf "branch\t%s\n", branch
      printf "risk_path\t%d\n", risk_path
      printf "conflicts_state\t%s\n", conflicts_state
      printf "stops_seen\t%d\n", stops_seen
      for (i = 1; i <= stop_n; i++) printf "stop_rule\t%s\n", stop_rules[i]
    }
  '
}

stop_rule_allowed() {  # <rule>
  case "$1" in
    small-change-with-sibling|held-sibling|third-branch|one-per-repo|one-per-repository) return 0 ;;
    *) return 1 ;;
  esac
}

cmd_check() {
  local project='' task="${FM_TASK_ID:-}" repo="$PWD" base_branch='' pr_url=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --project) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; project=$2; shift 2 ;;
      --task) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; task=$2; shift 2 ;;
      --repo) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; repo=$2; shift 2 ;;
      --base-branch) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; base_branch=$2; shift 2 ;;
      --pr-url) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; pr_url=$2; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done

  command -v jq >/dev/null 2>&1 || deny missing-jq
  [ -d "$repo" ] || deny invalid-repo
  if [ -z "$project" ] && [ -n "$task" ]; then
    project=$(project_from_meta "$task") || project=''
  fi
  [ -n "$project" ] || deny missing-project

  # 1. Project must be listed in config/gate-skip-projects.
  project_listed "$project" || deny project-not-listed

  # Verify git repo, committed HEAD, and clean tracked working tree.
  local head branch base_ref merge_base
  head=$(git -C "$repo" rev-parse --verify HEAD 2>/dev/null) || deny no-head
  branch=$(git -C "$repo" symbolic-ref --short HEAD 2>/dev/null || true)
  local tree_status
  tree_status=$(git -C "$repo" status --porcelain --untracked-files=normal 2>/dev/null) || deny dirty-worktree
  [ -z "$tree_status" ] || deny dirty-worktree
  base_ref=$(resolve_base_ref "$repo" "$base_branch") || deny missing-base-ref
  merge_base=$(git -C "$repo" merge-base "$base_ref" HEAD 2>/dev/null) || deny missing-merge-base

  # Private-names guard before allowing any direct push without validation.
  local pn_out pn_rc=0
  pn_out=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-private-names.sh" --quiet-no-list "$repo" "$merge_base..$head" 2>&1) || pn_rc=$?
  if [ "$pn_rc" -ne 0 ]; then
    printf 'gate-skip: no reason=private-names\n'
    [ -z "$pn_out" ] || printf '%s\n' "$pn_out" >&2
    exit 1
  fi

  # 6. No workflow in the repository uses require-no-mistakes.
  local wf
  if [ -d "$repo/.github/workflows" ]; then
    [ -r "$repo/.github/workflows" ] && [ -x "$repo/.github/workflows" ] || deny unreadable-workflow
    for wf in "$repo/.github/workflows"/*; do
      [ -f "$wf" ] || continue
      grep -Fq 'require-no-mistakes' "$wf" 2>/dev/null
      case "$?" in
        0) deny require-no-mistakes ;;
        1) ;;
        *) deny unreadable-workflow ;;
      esac
    done
  fi

  # 4 (file check). No dependency manifest or lockfile changed.
  local changed_files f
  changed_files=$(git -C "$repo" -c core.quotePath=false diff --no-renames --name-only "$merge_base...HEAD" 2>/dev/null) || deny diff-failed
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if is_dep_file "$f"; then
      deny dependency-change
    fi
  done <<< "$changed_files"

  # Run `no-mistakes axi triage` and parse structured fields.
  local triage_bin=${FM_GATE_SKIP_TRIAGE_BIN:-no-mistakes} triage_out triage_rc=0
  local -a triage_args=(axi triage)
  [ -z "$base_branch" ] || triage_args+=(--base-branch "$base_branch")
  triage_out=$( (cd "$repo" && "$triage_bin" "${triage_args[@]}") 2>&1 ) || triage_rc=$?
  case "$triage_rc" in
    0|3) ;;
    *) deny triage-error ;;
  esac

  local verdict='' tier='' gate='' prod_lines='' t_branch='' risk_path=0
  local conflicts_state='missing' stops_seen=0 k v
  local -a stop_rules=()
  while IFS=$'\t' read -r k v; do
    case "$k" in
      verdict) verdict=$v ;;
      tier) tier=$v ;;
      gate) gate=$v ;;
      production_lines) prod_lines=$v ;;
      branch) t_branch=$v ;;
      risk_path) risk_path=$v ;;
      conflicts_state) conflicts_state=$v ;;
      stops_seen) stops_seen=$v ;;
      stop_rule) stop_rules+=("$v") ;;
    esac
  done < <(printf '%s\n' "$triage_out" | parse_triage_toon)

  [ -n "$branch" ] || branch=$t_branch

  # Validate required structured triage fields.
  case "$verdict" in
    skip|go|stop) ;;
    *) deny missing-verdict ;;
  esac
  case "$tier" in
    DOCS|TEST|CODE) ;;
    RISK) deny risk-path ;;
    *) deny missing-tier ;;
  esac
  # 3. No risk path.
  [ "$risk_path" -eq 0 ] || deny risk-path

  # 2. production_lines <= 100.
  is_uint "$prod_lines" || deny missing-production-lines
  [ "$prod_lines" -le "$MAX_PRODUCTION_LINES" ] || deny over-line-limit

  # 4 (triage gate check). Safe small changes have gate skip or review, never run.
  case "$gate" in
    skip|review) ;;
    run) deny gate-run ;;
    *) deny missing-gate ;;
  esac

  # 5. No conflicts, and only allowlisted run-limiting/bundling stops.
  [ "$conflicts_state" = none ] || deny conflict
  if [ "$verdict" = stop ]; then
    [ "$stops_seen" -eq 1 ] && [ "${#stop_rules[@]}" -gt 0 ] || deny unknown-stop
    local rule
    for rule in "${stop_rules[@]}"; do
      stop_rule_allowed "$rule" || deny "stop:$rule"
    done
  fi

  # 7. Read .no-mistakes.yaml from default/base branch and run test and lint.
  local nm_yaml test_cmd lint_cmd
  nm_yaml=$(git -C "$repo" show "$base_ref:.no-mistakes.yaml" 2>/dev/null) || deny missing-no-mistakes-config
  test_cmd=$(printf '%s\n' "$nm_yaml" | extract_nm_command test) || deny missing-test-command
  lint_cmd=$(printf '%s\n' "$nm_yaml" | extract_nm_command lint) || deny missing-lint-command

  (cd "$repo" && bash -c "$test_cmd") >&2 || deny test-failed
  (cd "$repo" && bash -c "$lint_cmd") >&2 || deny lint-failed

  # 8. Write audit log line; if it cannot be written, do not skip.
  local now_iso files_json entry
  now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  files_json=$(printf '%s\n' "$changed_files" | awk 'NF' | jq -Rsc 'split("\n") | map(select(length > 0))') || deny log-unwritable
  entry=$(jq -cn \
    --arg time "$now_iso" \
    --arg project "$project" \
    --arg task "$task" \
    --arg branch "$branch" \
    --arg head "$head" \
    --argjson production_lines "$prod_lines" \
    --argjson files "$files_json" \
    --arg test "pass" \
    --arg lint "pass" \
    --arg pr_url "$pr_url" \
    '{time: $time, project: $project, task: $task, branch: $branch, head: $head,
      production_lines: $production_lines, files: $files, test: $test, lint: $lint,
      pr_url: (if $pr_url == "" then null else $pr_url end)}') || deny log-unwritable

  mkdir -p "$STATE" 2>/dev/null || deny log-unwritable
  [ ! -L "$LOG_FILE" ] || deny log-unwritable
  local appended=1
  fm_lock_acquire_wait_bounded "$LOG_LOCK" 30 || deny log-unwritable
  { printf '%s\n' "$entry" >> "$LOG_FILE"; } 2>/dev/null || appended=0
  fm_lock_release "$LOG_LOCK"
  [ "$appended" = 1 ] || deny log-unwritable

  printf 'gate-skip: skip project=%s task=%s head=%s production_lines=%s\n' \
    "$project" "${task:--}" "$head" "$prod_lines"
  exit 0
}

cmd_record_pr() {
  local head='' pr_url='' task=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --head) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; head=$2; shift 2 ;;
      --pr-url) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; pr_url=$2; shift 2 ;;
      --task) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; task=$2; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  [ -n "$head" ] && [ -n "$pr_url" ] || { usage >&2; exit 2; }
  command -v jq >/dev/null 2>&1 || { printf 'fm-gate-skip: jq is required\n' >&2; exit 1; }
  [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] || { printf 'fm-gate-skip: log file missing or symlinked\n' >&2; exit 1; }
  local tmp="$LOG_FILE.tmp.$$"
  fm_lock_acquire_wait_bounded "$LOG_LOCK" 30 || { printf 'fm-gate-skip: could not lock %s\n' "$LOG_FILE" >&2; exit 1; }
  if ! jq -c --arg head "$head" --arg task "$task" --arg pr_url "$pr_url" '
    if .head == $head and ($task == "" or .task == $task) then .pr_url = $pr_url else . end
  ' "$LOG_FILE" > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$LOG_LOCK"
    printf 'fm-gate-skip: could not update %s\n' "$LOG_FILE" >&2
    exit 1
  fi
  mv -f "$tmp" "$LOG_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; fm_lock_release "$LOG_LOCK"; exit 1; }
  fm_lock_release "$LOG_LOCK"
}

cmd_list() {
  [ "$#" -eq 0 ] || {
    case "$1" in
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  }
  [ -e "$LOG_FILE" ] || exit 0
  [ -f "$LOG_FILE" ] && [ -r "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] || {
    printf 'fm-gate-skip: cannot read %s\n' "$LOG_FILE" >&2
    exit 1
  }
  cat "$LOG_FILE"
}

case "${1:-}" in
  check) shift; cmd_check "$@" ;;
  record-pr) shift; cmd_record_pr "$@" ;;
  list) shift; cmd_list "$@" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
