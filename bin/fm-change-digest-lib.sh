#!/usr/bin/env bash
# jq programs below are single-quoted on purpose; their $names are jq variables.
# shellcheck disable=SC2016
# fm-change-digest-lib.sh - single owner of a ship task's change digest
# mechanics: the instructions a ship worker receives, the generic default change
# types, the merge-time flag read, and the provenance firstmate records itself.
# docs/change-digest.md owns what each digest member means.
#
# Two files per task, both under the home's data/<task-id>/:
#   change-digest.json             written by the ship worker from what it just
#                                  built, immediately before its ready report
#   change-digest.provenance.json  written only by firstmate (fm_change_digest_stamp):
#                                  harness, model, and effort from task metadata
#                                  and line counts from the branch diff, never
#                                  from the worker's say-so
#
# Functions:
#   fm_change_digest_path <data-dir> <task-id>
#   fm_change_digest_provenance_path <data-dir> <task-id>
#   fm_change_digest_block <data-dir> <config-dir> <task-id>
#       Print the brief section that tells a ship worker to write the digest.
#       bin/fm-brief.sh and bin/fm-promote.sh render it after the Definition of
#       done, so a promoted scout receives the same instruction.
#   fm_change_digest_flags <data-dir> <task-id> [<pr-url>]
#       Exit 0 when nothing pauses the merge: no digest, a digest that names a
#       different PR than <pr-url>, or a digest with no flags. Exit 1 when the
#       digest records tripped focus rules, printing one "<rule>: <reason>" line
#       each. Exit 2 when the digest exists but cannot be read as a digest,
#       printing why.
#   fm_change_digest_gate <data-dir> <task-id> <meta> <pr-url> <away> <captain-merge>
#       The merge pause both landing paths apply (bin/fm-pr-merge.sh and
#       bin/fm-merge-local.sh). An unattended landing - <away> is true, or the
#       task records yolo=on - whose flags read does not exit 0 returns 1 and
#       names why, unless <captain-merge> is true. Every other case returns 0.
#       <pr-url> is empty for a local landing.
#   fm_change_digest_provenance <meta> <config-dir>
#       Print the firstmate-measured provenance JSON for a live task. Read-only.
#   fm_change_digest_stamp <data-dir> <task-id> <meta> <config-dir>
#       Write that provenance atomically to change-digest.provenance.json, so it
#       outlives the task's metadata and local copy. Only a kind=ship task is
#       stamped, and a measurement with no changed files never replaces one that
#       has them. Called best effort by bin/fm-pr-check.sh whenever it records a
#       PR, including the merge-time re-record, by bin/fm-review-check.sh when it
#       records a review, and by bin/fm-merge-local.sh before it lands.
#   fm_task_base_ref <meta> <worktree> <head> <config-dir>
#       Print the base ref a task branch is compared against, the rule the
#       fleet-read commits command also uses. Returns 1 when none is found.
# Requires jq and git; sources bin/fm-dod-lib.sh, bin/fm-tangle-lib.sh, and
# bin/fm-pr-lib.sh. No side effects on source.

_FM_CHANGE_DIGEST_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-dod-lib.sh
declare -F fm_review_base >/dev/null 2>&1 || . "$_FM_CHANGE_DIGEST_LIB_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-tangle-lib.sh
declare -F fm_default_branch >/dev/null 2>&1 || . "$_FM_CHANGE_DIGEST_LIB_DIR/fm-tangle-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
declare -F fm_pr_url_parse >/dev/null 2>&1 || . "$_FM_CHANGE_DIGEST_LIB_DIR/fm-pr-lib.sh"

FM_CHANGE_DIGEST_SCHEMA=fm-change-digest.v1
FM_CHANGE_DIGEST_PROVENANCE_SCHEMA=fm-change-digest-provenance.v1

# The generic change types a home without config/change-focus.md uses.
FM_CHANGE_DIGEST_DEFAULT_TYPES='- `prompt`: instructions or prompt text a model reads.
- `mechanics`: code that decides behavior - logic, control flow, engine or algorithm changes.
- `metadata/schema`: data shapes, schemas, migrations, or recorded metadata.
- `config`: configuration values, flags, and settings.
- `tests`: tests and test fixtures.
- `docs`: documentation read by people.
- `UI`: what a person sees or interacts with.'

# The last value of <key>= in <meta>, or empty.
_fm_change_digest_meta() {  # <meta> <key>
  local line value=''
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) value=${line#*=} ;; esac
  done < "$1" 2>/dev/null || true
  printf '%s' "$value"
}

fm_change_digest_path() {  # <data-dir> <task-id>
  printf '%s/%s/change-digest.json' "$1" "$2"
}

fm_change_digest_provenance_path() {  # <data-dir> <task-id>
  printf '%s/%s/change-digest.provenance.json' "$1" "$2"
}

fm_change_digest_block() {  # <data-dir> <config-dir> <task-id>
  local data=$1 config=$2 id=$3 path focus
  path=$(fm_change_digest_path "$data" "$id")
  focus="$config/change-focus.md"
  cat <<EOF
# Change digest
Immediately before the \`done:\` line that reports your work ready for review - the PR, ready branch, published change, or uploaded review - write a change digest at \`$path\`.
It is never required before a \`done:\` that only hands off to validation.
Write it from what you just built, with no extra model call or tool; it lives outside the worktree, so it never touches your branch.
Read \`$focus\` first if it exists: it is this home's list of change types with their definitions and its red-flag rules in plain words.
When it does not exist, use these default types and no red-flag rules:
$FM_CHANGE_DIGEST_DEFAULT_TYPES
The digest is one JSON object of this shape:
\`\`\`json
{"schema": "$FM_CHANGE_DIGEST_SCHEMA", "task": "$id", "pr_url": "<full URL as the forge printed it, or null>", "forge": "<github, gitea, gitlab, forgejo, gerrit, external, or none>",
 "summary": ["<first line>", "<second line>"],
 "groups": [{"type": "<change type>", "why": "<one line>", "files": ["<repo-relative path>"], "size": "small|medium|large", "risk": "low|medium|high", "confidence": "low|medium|high"}],
 "absent_expected": ["<a change type the task would lead a reader to expect but the change does not contain>"],
 "flags": [{"rule": "<the red-flag rule, in its own words>", "reason": "<one line on how this change trips it>"}]}
\`\`\`
Group the changed files by change type; put each changed file in the one group that best describes it.
\`confidence\` is how sure you are the group's change is right, not how sure you are of its description.
Check every red-flag rule against the whole change and record each one it trips in \`flags\`, or leave \`flags\` empty.
A flag pauses an autonomous merge until the captain decides, so never leave out a rule the change trips.
Do not record the model, harness, effort, or line counts: firstmate measures those itself.
EOF
}

# Which PR a URL names; returns 1 when it does not parse as one. The path is
# compared without regard to case: GitHub, Forgejo/Gitea, and GitLab resolve it
# that way, and on any other forge the only effect is that a flag still pauses.
_fm_change_digest_pr_identity() {  # <url>
  (
    fm_pr_url_parse "$1" >/dev/null 2>&1 || exit 1
    printf '%s %s %s' "$FM_PR_HOST" "$(printf '%s' "$FM_PR_PATH" | tr '[:upper:]' '[:lower:]')" "$FM_PR_NUMBER"
  )
}

fm_change_digest_flags() {  # <data-dir> <task-id> [<pr-url>]
  local data=$1 id=$2 pr=${3:-} path digest_pr digest_identity out
  path=$(fm_change_digest_path "$data" "$id")
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ -L "$path" ]; then
    printf 'the change digest is not a regular file\n'
    return 2
  fi
  if ! out=$(jq -rs --arg schema "$FM_CHANGE_DIGEST_SCHEMA" '
      if length != 1 then error("not exactly one JSON value") else .[0] end
      | if type != "object" then error("not a JSON object")
      elif .schema != $schema then error("schema is not \($schema)")
      elif (.flags // []) | type != "array" then error("flags is not an array")
      else (.pr_url // "" | tostring), ((.flags // [])[] |
        if type == "object" then "\(.rule // "unnamed rule" | tostring): \(.reason // "no reason given" | tostring)"
        else "unnamed rule: \(tostring)" end | gsub("[\n\r]"; " "))
      end' "$path" 2>&1); then
    printf 'the change digest could not be read: %s\n' "$(printf '%s' "$out" | head -1)"
    return 2
  fi
  digest_pr=$(printf '%s\n' "$out" | head -1)
  if [ -n "$pr" ] && digest_identity=$(_fm_change_digest_pr_identity "$digest_pr") \
    && [ "$digest_identity" != "$(_fm_change_digest_pr_identity "$pr")" ]; then
    return 0
  fi
  out=$(printf '%s\n' "$out" | tail -n +2)
  [ -n "$out" ] || return 0
  printf '%s\n' "$out"
  return 1
}

fm_change_digest_gate() {  # <data-dir> <task-id> <meta> <pr-url> <away> <captain-merge>
  local data=$1 id=$2 meta=$3 pr=$4 away=$5 captain=$6 flags status=0
  flags=$(fm_change_digest_flags "$data" "$id" "$pr") || status=$?
  [ "$status" -ne 0 ] || return 0
  [ "$away" = true ] || [ "$(_fm_change_digest_meta "$meta" yolo)" = on ] || return 0
  if [ "$captain" = true ]; then
    printf 'note: merging task %s on the captain'"'"'s explicit word despite its change digest:\n' "$id" >&2
    printf '%s\n' "$flags" | sed 's/^/  - /' >&2
    return 0
  fi
  if [ "$status" -eq 1 ]; then
    printf 'error: merge paused for the captain - the change digest for task %s flags:\n' "$id" >&2
  else
    printf 'error: merge paused for the captain - task %s has a change digest that cannot be checked for flags:\n' "$id" >&2
  fi
  printf '%s\n' "$flags" | sed 's/^/  - /' >&2
  printf 'Hold the task for the captain with that reason; merge only on the captain'"'"'s explicit word, with --captain-merge. Nothing was merged.\n' >&2
  return 1
}

fm_task_base_ref() {  # <meta> <worktree> <head> <config-dir>
  local meta=$1 wt=$2 head=$3 config=$4 base default base_ref=''
  base=$(_fm_change_digest_meta "$meta" base_branch)
  default=$base
  [ -n "$default" ] || default=$(fm_default_branch "$wt") || return 1
  if git -C "$wt" --no-optional-locks rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" >/dev/null 2>&1; then
    base_ref=$(fm_review_base "$wt" "$default" "$head" "$(_fm_change_digest_meta "$meta" mode)" "$base" "$config" 2>/dev/null)
  elif git -C "$wt" --no-optional-locks rev-parse --verify --quiet "refs/heads/$default^{commit}" >/dev/null 2>&1; then
    base_ref="refs/heads/$default"
  fi
  [ -n "$base_ref" ] || return 1
  printf '%s\n' "$base_ref"
}

fm_change_digest_provenance() {  # <meta> <config-dir>
  local meta=$1 config=$2 wt branch head base_ref='' head_sha='' numstat='' diff_ok=false
  wt=$(_fm_change_digest_meta "$meta" worktree)
  branch=$(_fm_change_digest_meta "$meta" branch)
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    head=HEAD
    if [ -n "$branch" ] && git -C "$wt" --no-optional-locks show-ref --verify --quiet "refs/heads/$branch"; then
      head="refs/heads/$branch"
    fi
    if base_ref=$(fm_task_base_ref "$meta" "$wt" "$head" "$config") \
      && head_sha=$(git -C "$wt" --no-optional-locks rev-parse --verify --quiet "$head^{commit}" 2>/dev/null) \
      && numstat=$(git -C "$wt" --no-optional-locks diff --no-renames --numstat "$base_ref...$head" 2>/dev/null); then
      diff_ok=true
    fi
  fi
  printf '%s' "$numstat" | jq -cRs \
    --arg schema "$FM_CHANGE_DIGEST_PROVENANCE_SCHEMA" \
    --arg harness "$(_fm_change_digest_meta "$meta" harness)" \
    --arg model "$(_fm_change_digest_meta "$meta" model)" \
    --arg effort "$(_fm_change_digest_meta "$meta" effort)" \
    --arg branch "$branch" --arg base "${base_ref#refs/heads/}" --arg head "$head_sha" \
    --argjson diff "$diff_ok" --argjson now "$(date +%s)" '
    def nul: if . == "" then null else . end;
    ([split("\n")[] | select(length > 0) | split("\t")
      | {path: (.[2:] | join("\t")),
         binary: (.[0] == "-"),
         added: (if .[0] == "-" then 0 else (.[0] | tonumber) end),
         removed: (if .[1] == "-" then 0 else (.[1] | tonumber) end)}]) as $files
    | {schema: $schema, measured_at: $now,
       harness: ($harness | nul), model: ($model | nul), effort: ($effort | nul),
       branch: ($branch | nul), base: ($base | nul), head: ($head | nul),
       lines: (if $diff then {files: ($files | length), added: ([$files[].added] | add // 0),
               removed: ([$files[].removed] | add // 0)} else null end),
       files: (if $diff then $files else null end)}'
}

fm_change_digest_stamp() {  # <data-dir> <task-id> <meta> <config-dir>
  local data=$1 id=$2 meta=$3 config=$4 dir dest tmp
  [ -f "$meta" ] || return 1
  [ "$(_fm_change_digest_meta "$meta" kind)" = ship ] || return 0
  dir="$data/$id"
  dest=$(fm_change_digest_provenance_path "$data" "$id")
  mkdir -p "$dir" 2>/dev/null || return 1
  [ ! -L "$dest" ] || return 1
  tmp=$(mktemp "$dir/.change-digest-provenance.XXXXXX") || return 1
  if fm_change_digest_provenance "$meta" "$config" | jq -c --arg task "$id" '{task: $task} + .' > "$tmp" \
    && [ -s "$tmp" ]; then
    if ! jq -e '(.files // []) | length > 0' "$tmp" >/dev/null 2>&1 \
      && jq -e '(.files // []) | length > 0' "$dest" >/dev/null 2>&1; then
      rm -f "$tmp"
      return 0
    fi
    mv -f "$tmp" "$dest" && return 0
  fi
  rm -f "$tmp"
  return 1
}
