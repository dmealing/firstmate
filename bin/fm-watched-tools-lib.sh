# shellcheck shell=bash
# The single owner of config/watched-tools.json validation.
# Usage: . bin/fm-watched-tools-lib.sh
#
# docs/configuration.md owns the operator-facing schema. Sourced by
# bin/fm-tool-update-check.sh, which reports a problem, and bin/fm-settings.sh,
# which refuses to write a file these checks reject.

# jq can check that an announce_pattern is a non-empty single-line string, but
# only grep can say whether it compiles as an extended regular expression. A
# pattern grep refuses would silently disable that tool's update source, which is
# the exact failure this script exists to prevent.
announce_pattern_usable() {
  local pattern=$1 status
  printf '%s' '' | grep -qE -- "$pattern" 2>/dev/null
  status=$?
  [ "$status" -le 1 ]
}

# fm_watched_tools_problem <file>
# Print one line naming why <file> is not a valid registry, or nothing.
fm_watched_tools_problem() {
  local file=$1 problem status
  if ! command -v jq >/dev/null 2>&1; then
    echo 'jq is required to read the watched tool registry'
    return 0
  fi
  problem=$(jq -r '
    def tool_problem($t):
      if ($t | type) != "object" then "every entry in tools must be an object"
      elif ($t.name | type) != "string" or ($t.name | length) == 0 then "every tool needs a non-empty name"
      elif ($t.name | test("^[A-Za-z0-9._+-]+$") | not) then "tool name \($t.name) may use only letters, digits, dot, underscore, plus, and dash"
      elif ($t | has("command") | not) and ($t | has("git") | not) then "tool \($t.name) needs command, git, or both"
      elif ($t | has("command")) and (($t.command | type) != "string" or ($t.command | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) command must be a bare executable name"
      elif ($t | has("version_args")) and (($t.version_args | type) != "array" or ($t.version_args | length) == 0) then "tool \($t.name) version_args must be a non-empty array"
      elif ($t | has("version_args")) and ([$t.version_args[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:-]+$") | not))] | length) > 0 then "tool \($t.name) version_args must be simple flag strings without spaces"
      elif ($t | has("announce_pattern")) and (($t.announce_pattern | type) != "string" or ($t.announce_pattern | length) == 0 or ($t.announce_pattern | test("[[:cntrl:]]"))) then "tool \($t.name) announce_pattern must be a non-empty single-line string"
      elif ($t | has("announce_pattern")) and (($t | has("command")) | not) then "tool \($t.name) announce_pattern needs command"
      elif ($t | has("announce_args")) and (($t.announce_args | type) != "array" or ($t.announce_args | length) == 0) then "tool \($t.name) announce_args must be a non-empty array"
      elif ($t | has("announce_args")) and ([$t.announce_args[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:-]+$") | not))] | length) > 0 then "tool \($t.name) announce_args must be simple flag strings without spaces"
      elif ($t | has("announce_args")) and (($t | has("announce_pattern")) | not) then "tool \($t.name) announce_args needs announce_pattern"
      elif ($t | has("version_url")) and (($t.version_url | type) != "string" or ($t.version_url | test("^https://[^[:space:][:cntrl:]]+$") | not)) then "tool \($t.name) version_url must be one https URL"
      elif ($t | has("version_url")) and (($t | has("command")) | not) then "tool \($t.name) version_url needs command"
      elif ($t | has("git")) and (($t.git | type) != "object") then "tool \($t.name) git must be an object"
      elif ($t | has("git")) and (($t.git.repo | type) != "string" or ($t.git.repo | startswith("/") | not) or ($t.git.repo | test("[[:cntrl:]]"))) then "tool \($t.name) git.repo must be an absolute path on one line"
      elif ($t | has("git")) and ($t.git | has("remote")) and (($t.git.remote | type) != "string" or ($t.git.remote | test("^[A-Za-z0-9._-]+$") | not)) then "tool \($t.name) git.remote must be a simple remote name"
      elif ($t | has("git")) and ($t.git | has("branch")) and (($t.git.branch | type) != "string" or ($t.git.branch | test("^[A-Za-z0-9._/-]+$") | not)) then "tool \($t.name) git.branch must be a simple branch name"
      elif ($t | has("published")) and (($t.published | type) != "object") then "tool \($t.name) published must be an object"
      elif ($t | has("published")) and (($t | has("command")) | not) then "tool \($t.name) published needs command to report the installed version"
      elif ($t | has("published")) and ($t | has("version_url")) then "tool \($t.name) may set published or version_url, not both"
      elif ($t | has("published")) and ($t.published.source != "npm" and $t.published.source != "github") then "tool \($t.name) published.source must be npm or github"
      elif ($t | has("published")) and $t.published.source == "npm" and
        (($t.published.package | type) != "string" or ($t.published.package | test("^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$") | not)) then "tool \($t.name) published.package must be an npm package name"
      elif ($t | has("published")) and $t.published.source == "github" and
        (($t.published.repo | type) != "string" or ($t.published.repo | test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$") | not)) then "tool \($t.name) published.repo must be a GitHub owner/repo"
      elif ($t | has("published")) and
        (($t.published | keys) - (if $t.published.source == "npm" then ["source", "package"] else ["source", "repo"] end) | length) > 0 then "tool \($t.name) published has unsupported fields"
      else empty
      end;
    def problems:
      if type != "object" then ["the top level must be an object"]
      elif (.tools | type) != "array" then ["tools must be an array"]
      elif (.tools | length) == 0 then ["tools must list at least one tool"]
      else
        [.tools[] | tool_problem(.)]
        + (if ([.tools[].name] | unique | length) != (.tools | length) then ["tool names must be unique"] else [] end)
      end;
    problems | .[0] // "ok"
  ' "$file" 2>/dev/null)
  status=$?
  if [ "$status" -ne 0 ] || [ -z "$problem" ]; then
    echo 'the watched tool registry is not valid JSON'
  elif [ "$problem" != ok ]; then
    printf '%s\n' "$problem"
  fi
}

# fm_watched_tools_announce_problem <file>
# Print one line naming the first announce_pattern grep cannot compile, or
# nothing. Call only on a file fm_watched_tools_problem accepted.
fm_watched_tools_announce_problem() {
  local name announce
  while IFS=$'\037' read -r name announce; do
    if ! announce_pattern_usable "$announce"; then
      echo "tool $name announce_pattern is not a usable extended regular expression"
      return 0
    fi
  done < <(jq -r '.tools[] | select(.announce_pattern) | "\(.name)\u001f\(.announce_pattern)"' "$1" 2>/dev/null)
}
