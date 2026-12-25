#!/usr/bin/env bash
# Behavior tests for bin/fm-settings.sh, the AXI settings command an outside
# settings page calls against one firstmate home. Each case builds a private
# home and drives only the public commands: list, get, validate, and set.
# The coverage case proves every config/ file docs/configuration.md documents
# is a setting the command lists, so the catalog cannot fall behind the docs.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-settings)
SETTINGS="$ROOT/bin/fm-settings.sh"
DOC="$ROOT/docs/configuration.md"

# make_home <name>: echo a home with config/, data/, a project registry, and a
# few settings already set.
make_home() {
  local h=$TMP_ROOT/$1
  mkdir -p "$h/config/secondmate-accounts/work" "$h/data"
  cat > "$h/data/projects.md" <<'EOF'
- app [direct-PR branch=team/] - the app (added 2026-01-01)
- my tool - a tool with a spaced name (added 2026-01-02)
- review [no-mistakes forge=gerrit] - a Gerrit project (added 2026-01-03)
EOF
  printf 'on\n' > "$h/config/calm"
  : > "$h/config/fleet-ledger"
  printf 'hunter2-token\n' > "$h/config/t3code-token"
  printf 'ordinary\n' > "$h/config/secondmate-accounts/work/claude-account"
  printf '%s\n' "$h"
}

# st <home> <args...>: run the command against a home, never the caller's.
st() {
  local h=$1
  shift
  env -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE FM_HOME="$h" "$SETTINGS" "$@"
}

# home_digest <home>: fingerprint of every path, size, and content, so a case
# can prove a command wrote nothing.
home_digest() {
  (cd "$1" && find . -type f -exec cksum {} + | sort && find . | sort) | cksum
}

# jf <json> <filter>: read one field.
jf() { printf '%s\n' "$1" | jq -r "$2"; }

# owner_only <path>: "yes" when the file's mode is exactly 0600.
owner_only() { if [ -n "$(find "$1" -maxdepth 0 -perm 600)" ]; then echo yes; else echo no; fi; }

test_catalog_lists_every_documented_config_file() {
  local h listed missing='' f fam
  h=$(make_home coverage)
  listed=$(st "$h" list | jq -r '.settings[].file')
  # Every config/ path the doc names, outside dotted paths such as ~/.config/.
  while IFS= read -r f; do
    f=${f%.}; f=${f%/}
    case "$f" in
      config/secondmate-accounts/*/*) f="config/secondmate-accounts/<id>/${f##*/}" ;;
    esac
    case "$f" in
      *-)  # a family such as config/voice-*: at least one listed member
        fam=$f
        printf '%s\n' "$listed" | grep -q "^$fam" || missing="$missing $fam*"
        continue ;;
    esac
    printf '%s\n' "$listed" | grep -Fxq -- "$f" || missing="$missing $f"
  done < <(grep -oE '(^|[^.A-Za-z0-9_/~-])config/[A-Za-z0-9._<>-]+(/[A-Za-z0-9._<>-]+)*/?' "$DOC" \
    | sed -E 's|^[^c]*config/|config/|' | sort -u)
  [ -z "$missing" ] || fail "documented config files missing from the settings catalog:$missing"

  # And no listed setting points at a file or heading the doc no longer has.
  local sections stale=''
  while IFS=$'\t' read -r f sec; do
    case "$f" in
      config/secondmate-accounts/*/*) grep -Eq "config/secondmate-accounts/[^/ ]+/${f##*/}" "$DOC" || stale="$stale $f" ;;
      config/*) grep -Fq -- "$f" "$DOC" || stale="$stale $f" ;;
    esac
    grep -Fxq -e "## $sec" -e "### $sec" -e "#### $sec" -- "$DOC" || stale="$stale [$sec]"
  done < <(st "$h" list | jq -r '.settings[] | [.file, .section] | @tsv' | sort -u)
  [ -z "$stale" ] || fail "settings whose file or heading the doc no longer has:$stale"
  sections=$(st "$h" list | jq -r '[.settings[].applies] | unique | join(",")')
  assert_equals "next-spawn,next-start,next-use" "$sections" "every setting says when it applies"
  pass "the catalog lists every config file the configuration doc documents, and nothing stale"
}

test_list_shows_values_defaults_and_groups() {
  local h out before
  h=$(make_home list)
  before=$(home_digest "$h")
  out=$(st "$h" list)
  assert_equals fm-settings.list.v1 "$(jf "$out" .schema)" "list schema"
  assert_equals "$(jf "$out" '.settings | length')" "$(jf "$out" .count)" "count matches rows"
  assert_equals "on" "$(jf "$out" '.settings[] | select(.name == "calm") | .value')" "set enum value"
  assert_equals "off" "$(jf "$out" '.settings[] | select(.name == "calm") | .default')" "documented default"
  assert_equals "presentation" "$(jf "$out" '.settings[] | select(.name == "calm") | .group')" "group"
  assert_equals "on" "$(jf "$out" '.settings[] | select(.name == "fleet-ledger") | .value')" "flag present reads on"
  assert_equals "off" "$(jf "$out" '.settings[] | select(.name == "trace-context") | .value')" "flag absent reads off"
  assert_equals "true null" "$(jf "$out" '.settings[] | select(.name == "t3code-token") | "\(.redacted) \(.value)"')" "secret redacted"
  assert_not_contains "$out" "hunter2" "a secret's content never appears"
  assert_equals "ordinary" "$(jf "$out" '.settings[] | select(.name == "secondmate-accounts/work/claude-account") | .value')" "per-secondmate pin expanded"
  assert_equals "true" "$(jf "$out" '.settings[] | select(.name == "secondmate-accounts/<id>/claude-account") | .template')" "template row kept"
  assert_equals "direct-PR" "$(jf "$out" '.settings[] | select(.name == "project.app.mode") | .value')" "project mode"
  assert_equals "no-mistakes off" "$(jf "$out" '[.settings[] | select(.name == "project.my tool.mode" or .name == "project.my tool.yolo") | .value] | join(" ")')" "spaced project name"
  assert_equals "false" "$(jf "$out" '.settings[] | select(.name == "crew-harness") | .inherited')" "nothing is inherited on a primary home"
  out=$(st "$h" list --toon)
  assert_contains "$out" "schema: fm-settings.list.v1" "TOON scalar"
  assert_contains "$out" "settings[" "TOON table header"
  assert_contains "$out" "  calm,config/calm,presentation,enum,on|off,on,off,next-start,true,false,true,false,false,false," "TOON row"
  assert_contains "$out" ",applies,present,captain,settable,inherited,confidential,redacted,description}:" "TOON state columns"
  out=$(st "$h" get calm --toon)
  assert_contains "$out" "  values[2]: on,off" "TOON get"
  assert_equals "$before" "$(home_digest "$h")" "list and get write nothing"
  pass "list and get report values, defaults, groups, templates, projects, and redacted secrets, and write nothing"
}

test_validation_refusals() {
  local h out rc before
  h=$(make_home refuse)
  before=$(home_digest "$h")
  refuse() {  # <expected-text> <args...>
    local want=$1
    shift
    rc=0
    out=$(st "$h" "$@") || rc=$?
    expect_code 1 "$rc" "$*"
    assert_equals fm-settings.error.v1 "$(jf "$out" .schema)" "$* error schema"
    assert_contains "$(jf "$out" .error)" "$want" "$*"
  }
  refuse "must be one of: on, off" set calm maybe
  refuse "must be at least 1" set startup-memory-budget 0
  refuse "must be a whole number" set startup-memory-budget 12abc
  refuse "must be valid JSON" set crew-dispatch.json '{nope'
  refuse "must be a single line" set supervision-branch-model $'a\nb'
  refuse "must not start or end with whitespace" set calm ' on'
  refuse "must match" set contribution-reraise-interval soon
  refuse "is a secret" set t3code-token new-token
  refuse "is maintained by firstmate itself" set x-mode.env A=1
  refuse "captain-only" set claude-account ordinary
  refuse "must match" set claude-account relative/dir --captain
  refuse "written by hand only" set firstmate-role user --captain
  refuse "captain-only" set secondmate-accounts/work/claude-account ordinary
  refuse "captain-only" set project.app.yolo on
  refuse "captain-only" set watch.env 'FM_CHECK_INTERVAL=30'
  refuse "captain-only" set launch-env-allowlist --unset
  refuse "captain-only" set dispatch-never-send 'Acme'
  refuse "unknown setting" set no-such-setting 1
  refuse "is a template" get 'secondmate-accounts/<id>/claude-account'
  refuse "unknown or unsafe" get project.ghost.mode
  refuse "unknown or unsafe" set 'secondmate-accounts/../x/claude-account' ordinary --captain
  refuse "refused by the project registry" set project.review.yolo on --captain
  refuse "cannot be unset" set project.app.mode --unset
  rc=0
  out=$(st "$h" validate calm maybe) || rc=$?
  expect_code 1 "$rc" "validate refusal"
  assert_equals "false must be one of: on, off" "$(jf "$out" '"\(.valid) \(.reason)"')" "validate reason"
  out=$(st "$h" validate claude-account ordinary --captain)
  assert_equals "true" "$(jf "$out" .valid)" "captain validates a pin"
  rc=0
  out=$(st "$h" set calm on --bogus) || rc=$?
  expect_code 2 "$rc" "unknown flag"
  assert_contains "$(jf "$out" .help)" "--dry-run" "unknown flag lists valid flags"
  rc=0
  out=$(env -u FM_HOME "$SETTINGS" list) || rc=$?
  expect_code 1 "$rc" "FM_HOME required"
  assert_contains "$out" "FM_HOME must be set" "FM_HOME error"
  assert_equals "$before" "$(home_digest "$h")" "refusals write nothing"
  pass "set and validate refuse invalid values, captain-only and unsettable settings, and unknown names"
}

test_set_writes_backs_up_and_audits() {
  local h out bak
  h=$(make_home set)
  out=$(st "$h" set calm off --actor quarterdeck)
  assert_equals "true false on off next-start" "$(jf "$out" '"\(.changed) \(.dry_run) \(.old) \(.new) \(.applies)"')" "set result"
  assert_equals "off" "$(cat "$h/config/calm")" "file replaced"
  bak=$(jf "$out" .backup)
  assert_present "$bak" "backup kept"
  assert_equals "on" "$(cat "$bak")" "backup holds the previous file"
  assert_equals "calm config/calm on off quarterdeck false" \
    "$(jq -r '"\(.setting) \(.file) \(.old) \(.new) \(.actor) \(.captain)"' "$h/data/settings-audit.jsonl")" "audit line"
  jq -e '.time | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")' "$h/data/settings-audit.jsonl" >/dev/null || fail "audit time"

  out=$(st "$h" set calm off)
  assert_equals "false" "$(jf "$out" .changed)" "same value is a no-op"
  assert_equals 1 "$(wc -l < "$h/data/settings-audit.jsonl" | tr -d ' ')" "no-op not audited"

  st "$h" set trace-context on >/dev/null
  assert_present "$h/config/trace-context" "flag on creates the file"
  st "$h" set trace-context off >/dev/null
  assert_absent "$h/config/trace-context" "flag off removes the file"

  printf '{"rules":[]}\n' | st "$h" set crew-dispatch.json - >/dev/null
  assert_equals '{"rules":[]}' "$(cat "$h/config/crew-dispatch.json")" "stdin JSON written"
  assert_equals yes "$(owner_only "$h/data/settings-audit.jsonl")" "audit log is owner-only"
  assert_equals yes "$(owner_only "$bak")" "backup is owner-only"

  out=$(st "$h" set claude-account ordinary --captain)
  assert_equals "ordinary" "$(cat "$h/config/claude-account")" "captain sets a pin"
  assert_equals true "$(tail -n 1 "$h/data/settings-audit.jsonl" | jq -r .captain)" "captain recorded"

  out=$(st "$h" set calm --unset)
  assert_absent "$h/config/calm" "unset removes the file"
  assert_equals "null" "$(jf "$out" .new)" "unset reports null"

  st "$h" set 'project.my tool.mode' local-only >/dev/null
  st "$h" set project.app.yolo on --captain >/dev/null
  st "$h" set project.app.mode no-mistakes >/dev/null
  assert_equals "- app [no-mistakes branch=team/ +yolo] - the app (added 2026-01-01)" "$(sed -n 1p "$h/data/projects.md")" "project tokens rewritten in place"
  assert_equals "- my tool [local-only] - a tool with a spaced name (added 2026-01-02)" "$(sed -n 2p "$h/data/projects.md")" "bracket added"
  assert_equals "- review [no-mistakes forge=gerrit] - a Gerrit project (added 2026-01-03)" "$(sed -n 3p "$h/data/projects.md")" "other rows untouched"
  assert_equals "no-mistakes on" "$(FM_HOME="$h" "$ROOT/bin/fm-project-mode.sh" app)" "registry resolves to the new posture"
  pass "set replaces the file, keeps a backup, appends an audit line, and rewrites only the named project"
}

test_accepts_only_what_the_readers_accept() {
  local h out rc name value
  h=$(make_home readers)
  st "$h" set brief-include.md 'Use café — please 🚀' >/dev/null
  assert_equals 'Use café — please 🚀' "$(cat "$h/config/brief-include.md")" "non-ASCII markdown written"
  mkdir -p "$TMP_ROOT/comptes/José" "$TMP_ROOT/pi-root"
  st "$h" set claude-account "$TMP_ROOT/comptes/José" --captain >/dev/null
  assert_equals "$TMP_ROOT/comptes/José" "$(cat "$h/config/claude-account")" "non-ASCII path written"
  while IFS='|' read -r name value; do
    rc=0
    out=$(printf '%b' "$value" | st "$h" set "$name" - --captain --dry-run) || rc=$?
    expect_code 1 "$rc" "$name $value: $out"
  done <<'EOF'
brief-include.md|bell \a
calm|o\001n
startup-memory-budget|0100
claude-compact-window|200
claude-compact-window|100000
claude-compact-window|149999
claude-compact-window|1000001
claude-secondmate-compact-window|200000
claude-secondmate-compact-window|237999
claude-secondmate-compact-window|1000001
claude-compact-window|100000
claude-compact-window|149999
crew-dispatch.json|
crew-dispatch.json|{} {}
lavish-axi-host|a b
launch-env-tmux-session|fleet
supervision-host|nope
secondmate-accounts/work/omp-profile|Bad Name
secondmate-accounts/work/pi-account|ordinary
secondmate-accounts/work/pi-account|/no/such/pi-root\nanthropic
claude-account|/no/such/claude-root
secondmate-accounts/work/claude-account|/no/such/claude-root
crew-dispatch.json|{"rules":{}}
crew-dispatch.json|{"default":{"harness":"nope"}}
secondmate-harness|codx
secondmate-harness|muse
secondmate-harness|claude\nmate work: codx
codex-accounts|ordinary\n\nordinary
claude-accounts|ordinary
claude-worker-plugins-off|noatsign
crew-exclude-tools|two words
launch-env-allowlist|NOT-A-NAME
t3code-instances|claude=
secondmate-harness|mate work:
project-capacity|app zero
watched-tools.json|{"tools":[{"name":"x"}]}
watched-tools.json|{"tools":[{"name":"x","command":"x","announce_pattern":"("}]}
dispatch-credential-sources.json|{"typesafe":{"source":"env"}}
notes-audit.json|{"model":"local/qwen","anchor":"2026-01-05"}
notes-audit.json|{"harness":"claude","model":"local/qwen"}
EOF
  while IFS='|' read -r name value; do
    out=$(printf '%b' "$value" | st "$h" set "$name" - --captain --dry-run) || fail "$name $value refused: $out"
  done <<EOF
startup-memory-budget|100
claude-compact-window|inherit
claude-compact-window|150000
claude-secondmate-compact-window|inherit
claude-secondmate-compact-window|238000
claude-secondmate-compact-window|300000
crew-dispatch.json|{"rules":[]}
lavish-axi-host|host.example:4387
supervision-host|claude sonnet
secondmate-accounts/work/omp-profile|work
secondmate-accounts/work/pi-account|$TMP_ROOT/pi-root\nanthropic
crew-dispatch.json|{"default":{"harness":"codex","effort":"high"}}
codex-accounts|ordinary\n/srv/codex
claude-worker-plugins-off|# note\nsuperpowers@official
crew-exclude-tools|# note\nWebSearch
launch-env-allowlist|# note\nSSH_AUTH_SOCK
t3code-instances|claude=claudeAgent\ncodex=codex
secondmate-harness|claude\nmate work: codex
secondmate-harness|default
secondmate-harness|agy\nignored second line
project-capacity|app 2
watched-tools.json|{"tools":[{"name":"x","command":"x"}]}
dispatch-credential-sources.json|{"typesafe":{"source":"macos-keychain","service":"typesafe-api-key"}}
notes-audit.json|{"model":"local/qwen","anchor":"2026-01-04"}
EOF
  st "$h" set launch-env-allowlist HOME --captain >/dev/null
  st "$h" set launch-env-tmux-session fleet >/dev/null
  rc=0
  out=$(st "$h" set launch-env-allowlist --unset --captain) || rc=$?
  expect_code 1 "$rc" "allowlist stays while the tmux source needs it"
  printf '# tint\n\nSubtle extra\n' > "$h/config/rex-tint"
  assert_equals subtle "$(jf "$(st "$h" get rex-tint)" .setting.value)" "comments skipped as the reader does"
  printf '\ntmux\n' > "$h/config/backend"
  assert_equals tmux "$(jf "$(st "$h" get backend)" .setting.value)" "leading blank line skipped"
  pass "set accepts non-ASCII text and refuses content the setting's reader rejects"
}

test_secondmate_home_refuses_inherited_settings() {
  local h out rc
  h=$(make_home mate)
  printf 'mate1\n' > "$h/.fm-secondmate-home"
  printf 'claude\n' > "$h/config/crew-harness"
  out=$(st "$h" list)
  assert_equals "true claude" "$(jf "$out" '.settings[] | select(.name == "crew-harness") | "\(.inherited) \(.value)"')" "inherited setting marked"
  assert_equals "false" "$(jf "$out" '.settings[] | select(.name == "calm") | .inherited')" "home-local setting not marked"
  assert_equals "true" "$(jf "$(st "$h" get crew-harness)" .setting.inherited)" "get marks it too"
  rc=0
  out=$(st "$h" set crew-harness codex) || rc=$?
  expect_code 1 "$rc" "inherited setting refused"
  assert_contains "$(jf "$out" .error)" "inherited from the primary home; change it there" "inherited refusal reason"
  rc=0
  out=$(st "$h" validate crew-harness codex) || rc=$?
  expect_code 1 "$rc" "validate refuses it too"
  assert_equals claude "$(cat "$h/config/crew-harness")" "inherited file untouched"
  st "$h" set calm off >/dev/null
  assert_equals off "$(cat "$h/config/calm")" "home-local setting still settable"
  pass "a secondmate home marks and refuses the settings its primary home propagates"
}

test_confidential_values_stay_out_of_list_and_audit() {
  local h out
  h=$(make_home secret-lists)
  printf 'Acme Corp\n' > "$h/config/dispatch-never-send"
  printf 'wedge alarm text\n' > "$h/config/watch.env"
  out=$(st "$h" list)
  assert_not_contains "$out" "Acme" "list never shows a confidential value"
  assert_equals "true null true" "$(jf "$out" '.settings[] | select(.name == "dispatch-never-send") | "\(.redacted) \(.value) \(.present)"')" "confidential value redacted"
  assert_equals "wedge alarm text" "$(jf "$out" '.settings[] | select(.name == "watch.env") | .value')" "watch.env stays visible"
  assert_not_contains "$(st "$h" get dispatch-never-send)" "Acme" "get without --captain redacts"
  assert_equals "Acme Corp" "$(jf "$(st "$h" get dispatch-never-send --captain)" .setting.value)" "the captain can read it"
  printf 'Acme Corp\nBeta LLC\n' | st "$h" set dispatch-never-send - --captain >/dev/null
  assert_equals "Acme Corp
Beta LLC" "$(cat "$h/config/dispatch-never-send")" "the captain can change it"
  assert_equals "dispatch-never-send true null null" \
    "$(tail -n 1 "$h/data/settings-audit.jsonl" | jq -r '"\(.setting) \(.confidential) \(.old) \(.new)"')" "audit records the change, not the values"
  assert_not_contains "$(cat "$h/data/settings-audit.jsonl")" "Acme" "no confidential value in the audit log"
  pass "confidential lists are redacted in list, in get without --captain, and in the audit log"
}

# node_strips_types: true when the node on PATH can import a TypeScript module.
node_strips_types() {
  command -v node >/dev/null 2>&1 || return 1
  printf 'const probe: number = 1;\nexport default probe;\n' > "$TMP_ROOT/strip-probe.ts"
  NODE_NO_WARNINGS=1 node --input-type=module \
    -e 'await import((await import("node:url")).pathToFileURL(process.argv[1]).href)' \
    "$TMP_ROOT/strip-probe.ts" >/dev/null 2>&1
}

# documented_captain_only: the setting names the doc's captain-only list names,
# one per line, read from the bullet list under "These settings are captain-only:".
documented_captain_only() {
  # shellcheck disable=SC2016 # the backticks are literal Markdown, not expansions
  awk '/^These settings are captain-only:$/ { on = 1; next }
       on && /^- / { print; next }
       on && NF && !/^- / { exit }' "$DOC" | grep -oE '`[^`]+`' | tr -d '`'
}

test_captain_only_list_matches_the_docs() {
  local h doc mates listed name inst out rc missing='' extra=''
  h=$(make_home captain-list)
  doc=$(documented_captain_only)
  [ -n "$doc" ] || fail "the doc's captain-only list is empty or its lead-in line moved"
  # Every setting the command treats as captain-only is named in the doc.
  listed=$(st "$h" list | jq -r '.settings[] | select(.captain) | .name' \
    | sed -E 's|^secondmate-accounts/[^/]+/|secondmate-accounts/<id>/|; s|^project\.[^.]+\.|project.<name>.|' | sort -u)
  while IFS= read -r name; do
    case "$name" in
      secondmate-accounts/'<id>'/*) printf '%s\n' "$doc" | grep -Fxq 'secondmate-accounts/<id>/*' && continue ;;
    esac
    printf '%s\n' "$doc" | grep -Fxq -- "$name" || missing="$missing $name"
  done <<<"$listed"
  [ -z "$missing" ] || fail "captain-only settings the doc's list does not name:$missing"
  # Every setting the doc names is captain-only and refused without --captain.
  mates=$(st "$h" list | jq -r '.settings[].name | select(startswith("secondmate-accounts/work/"))')
  doc=${doc/'secondmate-accounts/<id>/*'/$mates}
  while IFS= read -r name; do
    case "$name" in
      'project.<name>.yolo') inst=project.app.yolo ;;
      *) inst=$name ;;
    esac
    [ "$(st "$h" get "$inst" | jq -r .setting.captain)" = true ] || { extra="$extra $name"; continue; }
    rc=0
    case "$inst" in
      project.*) out=$(st "$h" set "$inst" on) || rc=$? ;;
      *) out=$(st "$h" set "$inst" --unset) || rc=$? ;;
    esac
    [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "captain-only" || extra="$extra $name(not-refused)"
  done <<<"$doc"
  [ -z "$extra" ] || fail "settings the doc calls captain-only that the command does not treat that way:$extra"
  pass "the doc's captain-only list and the command's captain-only settings match, and each is refused without --captain"
}

test_set_refuses_reader_rejected_json_and_notes_a_missing_reader() {
  local h before out rc fakebin
  h=$(make_home strict-json)
  before=$(home_digest "$h")
  # A real set (no --dry-run) of content the registry or credential reader rejects
  # is refused with that reader's reason and writes nothing: no file, backup, or
  # audit line. The reasons come from bin/fm-tool-update-check.sh's registry rules
  # and fm_credsrc_check's declared-source rules.
  rc=0; out=$(printf '%s' '{"tools":[{"name":"x"}]}' | st "$h" set watched-tools.json - --captain) || rc=$?
  assert_equals 1 "$rc" "watched-tools.json without command or git is refused"
  assert_contains "$out" "needs command, git, or both" "the registry reader's reason"
  rc=0; out=$(printf '%s' '{"typesafe":{"source":"env"}}' | st "$h" set dispatch-credential-sources.json - --captain) || rc=$?
  assert_equals 1 "$rc" "a credential source the reader rejects is refused"
  assert_contains "$out" "is refused by its reader" "refused by the credential reader"
  assert_equals "$before" "$(home_digest "$h")" "a refused set writes nothing"

  # A node that cannot strip types (older than 22.18) leaves read-repetition.json
  # unchecked with a note naming the type-stripping error, not refused. The fake
  # node fails the way such a node does, with the error after a stack line.
  fakebin=$TMP_ROOT/old-node-bin
  mkdir -p "$fakebin"
  printf '%s\n' '#!/bin/sh' \
    'echo "node:internal/modules/esm/get_format:218" >&2' \
    'echo "TypeError [ERR_UNKNOWN_FILE_EXTENSION]: Unknown file extension \".ts\"" >&2' 'exit 1' > "$fakebin/node"
  chmod +x "$fakebin/node"
  rc=0; out=$(printf '%s' '{"enabled":true,"repeatLimit":3}' | PATH="$fakebin:$PATH" st "$h" set read-repetition.json - --dry-run) || rc=$?
  assert_equals 0 "$rc" "a correct file is not refused when the reader cannot run"
  assert_contains "$(jf "$out" .reader_note)" "reader unavailable" "set notes the unavailable reader"
  rc=0; out=$(printf '%s' '{"repeatLimit":1}' | PATH="$fakebin:$PATH" st "$h" validate read-repetition.json -) || rc=$?
  assert_equals 0 "$rc" "validate does not refuse when the reader cannot run"
  assert_contains "$(jf "$out" .reader_note)" "ERR_UNKNOWN_FILE_EXTENSION" "the note names the type-stripping error, not the first stack line"
  # With a node that strips types, the reader runs: no note, and content
  # its readLimits rejects (repeatLimit below 2) is refused.
  if node_strips_types; then
    out=$(printf '%s' '{"enabled":true,"repeatLimit":3}' | st "$h" validate read-repetition.json -)
    assert_equals "true null" "$(jf "$out" '"\(.valid) \(.reader_note)"')" "a correct file passes with no note when the reader runs"
    rc=0; out=$(printf '%s' '{"repeatLimit":1}' | st "$h" set read-repetition.json - --dry-run) || rc=$?
    assert_equals 1 "$rc" "content the reader rejects is refused when the reader runs"
    assert_contains "$out" "is refused by its reader" "refused by the read-repetition reader"
  else
    echo "# skip: this node cannot strip types, so the read-repetition reader cannot run here"
  fi
  pass "set refuses JSON its reader rejects, and notes rather than refuses when the read-repetition reader cannot run"
}

test_dry_run_writes_nothing() {
  local h out before
  h=$(make_home dry)
  before=$(home_digest "$h")
  out=$(st "$h" set calm off --dry-run)
  assert_equals "true true on off" "$(jf "$out" '"\(.changed) \(.dry_run) \(.old) \(.new)"')" "dry-run result"
  assert_equals "null" "$(jf "$out" .backup)" "dry-run makes no backup"
  out=$(st "$h" set project.app.mode local-only --dry-run)
  assert_equals "direct-PR local-only" "$(jf "$out" '"\(.old) \(.new)"')" "project dry-run"
  st "$h" set calm --unset --dry-run >/dev/null
  assert_equals "$before" "$(home_digest "$h")" "dry-run writes nothing"
  pass "dry-run reports the change and writes nothing"
}

test_queue_order_read_set_refusals_and_atomic_write() {
  local h out rc before bak
  h=$(make_home queue-order)
  cat > "$h/data/backlog.md" <<'EOF'
# Backlog

## In flight
- [ ] live-run - Running ship (repo: app) (since 2026-12-20)
- [ ] live-held - Running task waiting on captain (repo: app) (since 2026-12-20) (hold: decide) (hold-kind: captain)

## Queued
- [ ] q-1 - First queued (repo: app) (since 2026-12-20)
- [ ] q-2 - Second queued (repo: app) (since 2026-12-20)
- [ ] q-3 - Third queued (repo: app) (since 2026-12-20)
- [ ] h-1 - Held queued call (repo: app) (since 2026-12-20) (hold: confirm) (hold-kind: captain)

## Done
- [x] closed-1 - Finished work (done 2026-12-20)
EOF
  out=$(st "$h" get queue-order)
  assert_equals "false null data/queue-order" "$(jf "$out" '.setting | "\(.present) \(.value) \(.file)"')" "absent queue-order"

  # Multi-move full replacement via stdin, covering queued and both held forms.
  out=$(printf 'q-3\nh-1\nlive-held\nq-1\n' | st "$h" set queue-order - --actor quarterdeck)
  assert_equals "true false next-use" "$(jf "$out" '"\(.changed) \(.dry_run) \(.applies)"')" "first set"
  assert_equals $'q-3\nh-1\nlive-held\nq-1' "$(cat "$h/data/queue-order")" "queue-order file written"
  assert_equals $'q-3\nh-1\nlive-held\nq-1' "$(jf "$(st "$h" get queue-order)" .setting.value)" "get reads active order"
  assert_equals "queue-order data/queue-order quarterdeck" \
    "$(tail -n 1 "$h/data/settings-audit.jsonl" | jq -r '"\(.setting) \(.file) \(.actor)"')" "audit line recorded"

  # Repeat same order is a no-op.
  out=$(printf 'q-3\nh-1\nlive-held\nq-1\n' | st "$h" set queue-order -)
  assert_equals "false" "$(jf "$out" .changed)" "identical order is a no-op"

  # Full replacement backs up the previous file and replaces atomically.
  out=$(printf 'q-2\nq-3\n' | st "$h" set queue-order - --actor quarterdeck)
  assert_equals "true" "$(jf "$out" .changed)" "replacement changed"
  bak=$(jf "$out" .backup)
  assert_present "$bak" "previous queue-order backed up"
  assert_equals yes "$(owner_only "$bak")" "queue-order backup is owner-only"
  assert_equals $'q-2\nq-3' "$(cat "$h/data/queue-order")" "replaced atomically"

  # Refusals write nothing and leave data/queue-order intact.
  before=$(home_digest "$h")
  refuse_qo() {
    local want=$1 payload=$2
    rc=0
    out=$(printf '%b' "$payload" | st "$h" set queue-order -) || rc=$?
    expect_code 1 "$rc" "refuse $want: $out"
    assert_equals fm-settings.error.v1 "$(jf "$out" .schema)" "error schema"
    assert_contains "$(jf "$out" .error)" "$want" "refusal reason"
  }
  refuse_qo "unknown task id 'ghost'" 'q-1\nghost\n'
  refuse_qo "closed task id 'closed-1'" 'q-1\nclosed-1\n'
  refuse_qo "in-flight task id 'live-run'" 'q-1\nlive-run\n'
  refuse_qo "duplicate task id 'q-1'" 'q-1\nq-2\nq-1\n'
  refuse_qo "invalid task id '../bad'" '../bad\n'
  refuse_qo "invalid task id 'two words'" 'two words\n'
  refuse_qo "invalid task id '#comment'" '#comment\n'
  refuse_qo "empty line" 'q-1\n\nq-2\n'

  # validate refuses invalid ids and accepts valid ones without writing.
  rc=0
  out=$(printf 'closed-1\n' | st "$h" validate queue-order -) || rc=$?
  expect_code 1 "$rc" "validate closed id"
  assert_contains "$(jf "$out" .reason)" "closed task id 'closed-1'" "validate reason"
  out=$(printf 'q-1\nh-1\n' | st "$h" validate queue-order -)
  assert_equals "true" "$(jf "$out" .valid)" "validate valid order"
  out=$(printf 'q-1\n' | st "$h" set queue-order - --dry-run)
  assert_equals "true true" "$(jf "$out" '"\(.changed) \(.dry_run)"')" "dry-run reports change"
  assert_equals "$before" "$(home_digest "$h")" "refusals, validate, and dry-run write nothing"

  # Closed and vanished ids drop out silently on read.
  printf 'closed-1\nghost\nlive-run\nq-3\nh-1\n' > "$h/data/queue-order"
  assert_equals $'q-3\nh-1' "$(jf "$(st "$h" get queue-order)" .setting.value)" "closed, vanished, and unheld in-flight ids drop out on read"

  # Clearing via empty value and --unset.
  out=$(printf '' | st "$h" set queue-order -)
  assert_equals '""' "$(jf "$out" '.new | tojson')" "empty value clears order"
  out=$(st "$h" set queue-order --unset)
  assert_absent "$h/data/queue-order" "unset removes queue-order"
  assert_equals "false null" "$(jf "$(st "$h" get queue-order)" '.setting | "\(.present) \(.value)"')" "absent after unset"

  # Symlink is refused on set and unreadable on get.
  printf 'secret\n' > "$TMP_ROOT/outside-queue-order"
  ln -s "$TMP_ROOT/outside-queue-order" "$h/data/queue-order"
  assert_equals "true" "$(jf "$(st "$h" get queue-order)" .setting.unreadable)" "symlink reported unreadable"
  rc=0
  out=$(printf 'q-1\n' | st "$h" set queue-order -) || rc=$?
  expect_code 1 "$rc" "symlink refused on set"
  assert_contains "$(jf "$out" .error)" "symlink" "symlink refusal reason"
  assert_equals "secret" "$(cat "$TMP_ROOT/outside-queue-order")" "symlink target untouched"
  rm -f "$h/data/queue-order"

  # Secondmate homes keep their own queue-order (never inherited).
  printf 'mate1\n' > "$h/.fm-secondmate-home"
  assert_equals "false" "$(jf "$(st "$h" get queue-order)" .setting.inherited)" "queue-order is not inherited"
  printf 'q-2\nq-1\n' | st "$h" set queue-order - >/dev/null
  assert_equals $'q-2\nq-1' "$(cat "$h/data/queue-order")" "secondmate sets its own queue-order"
  pass "queue-order reads active order, sets atomically with backup/audit, refuses bad ids/symlinks, and stays per-home"
}

test_switched_on_estate_routes_project_settings_to_plan() {
  local h qd fakebin log out rc before
  h=$(make_home plan-switched)
  qd="$TMP_ROOT/plan-switched-qd"
  fakebin="$TMP_ROOT/plan-switched-fakebin"
  log="$TMP_ROOT/plan-switched-work-axi.log"
  mkdir -p "$qd" "$fakebin"
  : > "$log"

  # Stand-in work-axi: records each argv (NUL-free, tab-separated) and, on
  # success, rewrites the target line in data/projects.md as the real Plan does.
  cat > "$fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
set -u
{
  printf '%s' "$1"
  shift
  for a in "$@"; do printf '\t%s' "$a"; done
  printf '\n'
} >> "$FAKE_WORK_AXI_LOG"
if [ -n "${FAKE_WORK_AXI_REFUSE:-}" ]; then
  printf 'error: %s\n' "$FAKE_WORK_AXI_REFUSE" >&2
  exit 1
fi
if [ -n "${FAKE_WORK_AXI_PRINT_HOME:-}" ]; then
  # Args after shift above are not needed; re-parse from the last log line.
  IFS=$'\t' read -r _cmd _sub proj _hflag _estate _dflag delivery < <(tail -n 1 "$FAKE_WORK_AXI_LOG")
  if [ "${_cmd:-}" = project ] && [ "${_sub:-}" = set ]; then
    awk -v n="$proj" -v del="$delivery" '
      {
        prefix = "- " n; plen = length(prefix)
        if (substr($0, 1, plen) == prefix) {
          after = substr($0, plen + 1)
          if (after == "" || substr(after, 1, 2) == " [" || substr(after, 1, 3) == " - ") {
            rest = after
            if (substr(after, 1, 2) == " [") { c = index(after, "]"); rest = substr(after, c + 1) }
            print prefix (del == "" ? "" : " [" del "]") rest
            next
          }
        }
        print
      }' "$FAKE_WORK_AXI_PRINT_HOME/data/projects.md" > "$FAKE_WORK_AXI_PRINT_HOME/data/projects.md.tmp"
    mv "$FAKE_WORK_AXI_PRINT_HOME/data/projects.md.tmp" "$FAKE_WORK_AXI_PRINT_HOME/data/projects.md"
  fi
fi
exit 0
SH
  chmod +x "$fakebin/work-axi"

  # 1. Not switched on (config lists another estate, not this home): edits file directly, never calls work-axi.
  printf '{"fleetHomes":["Other=%s/other","sample-shop=%s"],"listsSource":{"Other":"work-db"}}\n' "$TMP_ROOT" "$h" > "$qd/config.json"
  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" st "$h" set project.app.mode no-mistakes)
  assert_equals "true" "$(jf "$out" .changed)" "not-switched-on set changed"
  assert_equals "" "$(cat "$log")" "not-switched-on estate called work-axi"
  assert_equals "- app [no-mistakes branch=team/] - the app (added 2026-01-01)" "$(sed -n 1p "$h/data/projects.md")" \
    "not-switched-on estate rewrote data/projects.md directly"
  # Put app back to direct-PR for the switched-on checks.
  PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" st "$h" set project.app.mode direct-PR >/dev/null

  # 2. Switched on: mode and yolo call work-axi project set with all bracket words, never rewriting data/projects.md directly.
  printf '{"fleetHomes":["sample-shop=%s"],"listsSource":{"sample-shop":"work-db"}}\n' "$h" > "$qd/config.json"
  # Dry-run validates without calling work-axi.
  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" st "$h" set project.app.yolo on --captain --dry-run)
  assert_equals "true true" "$(jf "$out" '"\(.changed) \(.dry_run)"')" "switched-on dry-run"
  assert_equals "" "$(cat "$log")" "dry-run called work-axi"

  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" FAKE_WORK_AXI_PRINT_HOME="$h" \
    st "$h" set project.app.yolo on --captain)
  assert_equals "true false off on" "$(jf "$out" '"\(.changed) \(.dry_run) \(.old) \(.new)"')" "switched-on yolo on result"
  assert_equals "null" "$(jf "$out" '.backup // null')" "switched-on set made no file backup"
  assert_equals $'project\tset\tapp\t--home\tsample-shop\t--delivery\tdirect-PR branch=team/ +yolo' "$(tail -n 1 "$log")" \
    "yolo on passed all bracket words to work-axi"

  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" FAKE_WORK_AXI_PRINT_HOME="$h" \
    st "$h" set project.app.mode no-mistakes)
  assert_equals "true" "$(jf "$out" .changed)" "switched-on mode change result"
  assert_equals $'project\tset\tapp\t--home\tsample-shop\t--delivery\tno-mistakes branch=team/ +yolo' "$(tail -n 1 "$log")" \
    "mode change passed all bracket words to work-axi"

  # Spaced project name and clearing back to empty delivery.
  PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" FAKE_WORK_AXI_PRINT_HOME="$h" \
    st "$h" set 'project.my tool.yolo' on --captain >/dev/null
  assert_equals $'project\tset\tmy tool\t--home\tsample-shop\t--delivery\t+yolo' "$(tail -n 1 "$log")" \
    "spaced project name passed verbatim"
  PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" FAKE_WORK_AXI_PRINT_HOME="$h" \
    st "$h" set 'project.my tool.yolo' off --captain >/dev/null
  assert_equals $'project\tset\tmy tool\t--home\tsample-shop\t--delivery\t' "$(tail -n 1 "$log")" \
    "clearing last token passed empty delivery"

  # 3. work-axi refusing: reports the error, exits 1, leaves data/projects.md and audit untouched.
  before=$(cat "$h/data/projects.md")
  local audit_lines
  audit_lines=$(wc -l < "$h/data/settings-audit.jsonl" | tr -d ' ')
  rc=0
  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" \
    FAKE_WORK_AXI_REFUSE="data/projects.md of sample-shop was changed by hand; nothing was changed" \
    st "$h" set project.app.mode direct-PR) || rc=$?
  expect_code 1 "$rc" "work-axi refusal exits 1"
  assert_equals fm-settings.error.v1 "$(jf "$out" .schema)" "work-axi refusal error schema"
  assert_contains "$(jf "$out" .error)" "changed by hand" "work-axi refusal message preserved"
  assert_equals "$before" "$(cat "$h/data/projects.md")" "work-axi refusal left data/projects.md unchanged"
  assert_equals "$audit_lines" "$(wc -l < "$h/data/settings-audit.jsonl" | tr -d ' ')" "work-axi refusal wrote no audit line"

  # 4. Present but malformed or unreadable Quarterdeck config stops the write without editing the file.
  : > "$log"
  printf '{broken-json\n' > "$qd/config.json"
  rc=0
  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" st "$h" set project.app.mode direct-PR) || rc=$?
  expect_code 1 "$rc" "malformed Quarterdeck config exits 1"
  assert_contains "$(jf "$out" .error)" "Quarterdeck config is unreadable" "malformed config plain message"
  assert_equals "$before" "$(cat "$h/data/projects.md")" "malformed config left data/projects.md unchanged"
  assert_equals "" "$(cat "$log")" "malformed config never called work-axi"

  printf '{"fleetHomes":[]}\n' > "$qd/config.json"
  chmod 000 "$qd/config.json"
  rc=0
  out=$(PATH="$fakebin:$PATH" QUARTERDECK_HOME="$qd" FAKE_WORK_AXI_LOG="$log" st "$h" set project.app.mode direct-PR) || rc=$?
  chmod 600 "$qd/config.json"
  expect_code 1 "$rc" "unreadable Quarterdeck config exits 1"
  assert_contains "$(jf "$out" .error)" "Quarterdeck config is unreadable" "unreadable config plain message"
  assert_equals "$before" "$(cat "$h/data/projects.md")" "unreadable config left data/projects.md unchanged"

  pass "switched-on estate routes project mode and yolo to work-axi, and refuses on work-axi failure or unreadable Quarterdeck config"
}

fm_test_run \
  test_captain_only_list_matches_the_docs \
  test_catalog_lists_every_documented_config_file \
  test_list_shows_values_defaults_and_groups \
  test_validation_refusals \
  test_set_writes_backs_up_and_audits \
  test_accepts_only_what_the_readers_accept \
  test_secondmate_home_refuses_inherited_settings \
  test_confidential_values_stay_out_of_list_and_audit \
  test_set_refuses_reader_rejected_json_and_notes_a_missing_reader \
  test_dry_run_writes_nothing \
  test_queue_order_read_set_refusals_and_atomic_write \
  test_switched_on_estate_routes_project_settings_to_plan
