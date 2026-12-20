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
claude-compact-window|1000001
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
read-repetition.json|{"repeatLimit":1}
EOF
  while IFS='|' read -r name value; do
    out=$(printf '%b' "$value" | st "$h" set "$name" - --captain --dry-run) || fail "$name $value refused: $out"
  done <<EOF
startup-memory-budget|100
claude-compact-window|inherit
claude-compact-window|100000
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
read-repetition.json|{"enabled":true,"repeatLimit":3}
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

fm_test_run \
  test_catalog_lists_every_documented_config_file \
  test_list_shows_values_defaults_and_groups \
  test_validation_refusals \
  test_set_writes_backs_up_and_audits \
  test_accepts_only_what_the_readers_accept \
  test_secondmate_home_refuses_inherited_settings \
  test_confidential_values_stay_out_of_list_and_audit \
  test_dry_run_writes_nothing
