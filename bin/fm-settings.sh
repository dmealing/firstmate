#!/usr/bin/env bash
# jq programs below are single-quoted on purpose; their $names are jq variables.
# shellcheck disable=SC2016
# fm-settings.sh - AXI settings command for one firstmate home: list, read,
# validate, and change the home's documented settings without spending model
# tokens. Built for an outside settings page and for operators.
#
# Usage (FM_HOME must be set explicitly; there is no default home):
#   fm-settings.sh [list] [--toon]
#   fm-settings.sh get <name> [--captain] [--toon]
#   fm-settings.sh validate <name> <value> [--captain] [--toon]
#   fm-settings.sh set <name> <value> [--dry-run] [--captain] [--actor A] [--toon]
#   fm-settings.sh set <name> --unset [--dry-run] [--captain] [--actor A] [--toon]
#   A <value> of "-" is read from stdin (for multi-line, JSON, and Markdown settings).
#
# The catalog is docs/configuration-settings.json, the declared table kept next
# to docs/configuration.md (the schema owner); its "Settings command" section
# owns the catalog fields, the output shapes, and when each kind of setting
# takes effect. Output is one JSON object on stdout by default, stamped with
# "schema": "fm-settings.<command>.v1"; --toon prints the same content as TOON.
# Errors are printed the same way with "schema": "fm-settings.error.v1".
# Exit 0: success, including a no-op set. Exit 1: refused (unknown setting,
# invalid value, captain-only, not settable, write failure) or FM_HOME/jq
# missing. Exit 2: bad usage.
#
# Read-only by default: list, get, and validate never write. set validates
# first and refuses with a reason; --dry-run stops there. A real set takes a
# home-local lock, copies the previous file to
# data/settings-backups/<file>.<UTC stamp>, replaces the file atomically (or
# removes it for --unset and a flag set off), and appends one JSON line
# {time, setting, file, old, new, actor, captain} to data/settings-audit.jsonl.
# Backups and the audit log are created mode 0600. Nothing here restarts,
# signals, or steers any session; the catalog's "applies" field says when
# firstmate picks a change up.
#
# Settings with catalog "captain": true (account pins and lists, merge posture,
# and settings that run commands or loosen a safety boundary) change only with
# an explicit --captain flag; a setting its own section says is written by hand
# (catalog "hand_only") is never written. A "confidential" setting's value is
# redacted in list, in get without --captain, and in the audit log. On a
# secondmate home, a setting the primary home propagates (FM_INHERITABLE_CONFIG
# in bin/fm-config-inherit-lib.sh) is marked inherited and refused, because the
# primary's copy overwrites it. Per-project delivery mode and merge posture live
# in the data/projects.md registry; set rewrites only that project's bracket
# tokens and refuses any result bin/fm-project-mode.sh would refuse or resolve
# differently. On an estate switched on in Quarterdeck (`listsSource` in
# $QUARTERDECK_HOME/config.json), set updates the Plan through
# `work-axi project set <project> --home <estate> --delivery "<tokens>"`
# instead of editing data/projects.md, and refuses on an unreadable config or a
# work-axi error without touching the file. The per-home explicit queue order lives in data/queue-order
# ("store": "data"); get reads only active queued and held ids, validate and
# set refuse unknown, closed, unheld in-flight, duplicate, or unsafe task ids
# and write atomically under the shared queue-order lock.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CATALOG="$SCRIPT_DIR/../docs/configuration-settings.json"
SELF="${BASH_SOURCE[0]}"

# shellcheck source=bin/fm-queue-order-lib.sh
. "$SCRIPT_DIR/fm-queue-order-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh
. "$SCRIPT_DIR/fm-plan-parent-lib.sh"

TOON=0
emit_raw() {  # <json>: print as JSON or TOON
  if [ "$TOON" -eq 1 ]; then
    printf '%s\n' "$1" | jq -r "$TOON_JQ"
  else
    printf '%s\n' "$1"
  fi
}

# Generic JSON -> TOON encoder (objects, primitive arrays, uniform tabular
# arrays of flat objects, and list items for anything else).
TOON_JQ='
def pad($n): [range($n)] | map(" ") | join("");
def prim: (type != "object" and type != "array");
def tk: if test("^[A-Za-z_][A-Za-z0-9_.]*$") then . else tojson end;
def tq:
  if type == "string" then
    if . == "" or test("^\\s|\\s$") or test("[,:\"\\\\\\[\\]{}#]") or (explode | any(. < 32))
       or test("^(true|false|null)$") or test("^-?[0-9]+(\\.[0-9]+)?([eE][-+]?[0-9]+)?$")
       or startswith("-")
    then tojson else . end
  elif type == "null" then "null"
  else tojson end;
def tabular: length > 0 and all(.[]; type == "object")
  and ((map(keys_unsorted) | unique | length) == 1)
  and all(.[]; [.[]] | all(prim));
def lines($ind):
  to_entries | map(
    .key as $k | .value as $v |
    if ($v | type) == "object" then
      if ($v | length) == 0 then ["\(pad($ind))\($k | tk):"]
      else ["\(pad($ind))\($k | tk):"] + ($v | lines($ind + 2)) end
    elif ($v | type) == "array" then
      if ($v | length) == 0 then ["\(pad($ind))\($k | tk)[0]:"]
      elif ($v | all(prim)) then ["\(pad($ind))\($k | tk)[\($v | length)]: \($v | map(tq) | join(","))"]
      elif ($v | tabular) then
        ($v[0] | keys_unsorted) as $f
        | ["\(pad($ind))\($k | tk)[\($v | length)]{\($f | map(tk) | join(","))}:"]
          + ($v | map(. as $r | pad($ind + 2) + ($f | map($r[.] | tq) | join(","))))
      else
        ["\(pad($ind))\($k | tk)[\($v | length)]:"]
        + ($v | map(
            if prim then [pad($ind + 2) + "- " + tq]
            elif type == "object" then
              (lines($ind + 4)) as $l
              | [pad($ind + 2) + "- " + ($l[0] | ltrimstr(pad($ind + 4)))] + $l[1:]
            else [pad($ind + 2) + "- " + tojson] end) | add)
      end
    else ["\(pad($ind))\($k | tk): \($v | tq)"] end) | add // [];
lines(0) | join("\n")'

usage() {
  sed -n '/^# Usage/,/^#$/p' "$SELF" | sed 's/^# \{0,1\}//'
}

# err <exit> <message> [help]: structured error on stdout, then exit.
err() {
  local code=$1 msg=$2 help=${3:-}
  if command -v jq >/dev/null 2>&1; then
    emit_raw "$(jq -cn --arg e "$msg" --arg h "$help" \
      '{schema:"fm-settings.error.v1", error:$e} + (if $h == "" then {} else {help:$h} end)')"
  else
    printf '{"schema":"fm-settings.error.v1","error":"%s"}\n' "$msg"
  fi
  exit "$code"
}
die_usage() { err 2 "$1" "${2:-run \`fm-settings.sh --help\` for usage}"; }

# --- arguments ------------------------------------------------------------
for a in "$@"; do
  case "$a" in -h|--help) usage; exit 0 ;; --toon) TOON=1 ;; esac
done

SUB=list
case "${1:-}" in
  list|get|validate|set) SUB=$1; shift ;;
  ''|--*) : ;;
  *) die_usage "unknown command '$1'" "commands: list, get, validate, set" ;;
esac

NAME=
VALUE=
HAVE_VALUE=0
OPT_DRY=0
OPT_CAPTAIN=0
OPT_UNSET=0
OPT_ACTOR=
valid_flags() {
  case "$SUB" in
    list) echo "--toon" ;;
    get) echo "--captain, --toon" ;;
    validate) echo "--captain, --toon" ;;
    set) echo "--dry-run, --captain, --unset, --actor, --toon" ;;
  esac
}
while [ $# -gt 0 ]; do
  case "$SUB:$1" in
    *:--toon) shift ;;
    set:--dry-run) OPT_DRY=1; shift ;;
    set:--captain|validate:--captain|get:--captain) OPT_CAPTAIN=1; shift ;;
    set:--unset) OPT_UNSET=1; shift ;;
    set:--actor) [ $# -ge 2 ] || die_usage "--actor needs a value"; OPT_ACTOR=$2; shift 2 ;;
    *:--*) die_usage "unknown flag $1 for \`$SUB\`" "valid flags for \`$SUB\`: $(valid_flags) (--help always allowed)" ;;
    *)
      if [ "$SUB" = list ]; then
        die_usage "unexpected argument '$1' for \`list\`"
      elif [ -z "$NAME" ]; then
        NAME=$1
      elif [ "$HAVE_VALUE" -eq 0 ] && [ "$SUB" != get ]; then
        VALUE=$1; HAVE_VALUE=1
      else
        die_usage "unexpected argument '$1' for \`$SUB\`"
      fi
      shift ;;
  esac
done

command -v jq >/dev/null 2>&1 || err 1 "jq not found"
[ -n "${FM_HOME:-}" ] || err 1 "FM_HOME must be set explicitly to the home to read" \
  "FM_HOME=/path/to/home fm-settings.sh"
[ -d "$FM_HOME" ] || err 1 "FM_HOME is not a directory: $FM_HOME"
[ -f "$CATALOG" ] || err 1 "settings catalog missing: $CATALOG"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REGISTRY="$DATA/projects.md"
NOW=$(date +%s)

# On a secondmate home, the config/ paths the primary home propagates over this
# home's own copy (one per line); empty on a primary home.
INHERITED=
if [ -f "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ]; then
  # shellcheck source=bin/fm-config-inherit-lib.sh
  . "$SCRIPT_DIR/fm-config-inherit-lib.sh"
  INHERITED=$(fm_config_inherit_items | grep '^config/')
fi
is_inherited() {  # <file>
  [ -n "$INHERITED" ] && printf '%s\n' "$INHERITED" | grep -Fxq -- "$1"
}

case "$SUB" in
  get|validate|set) [ -n "$NAME" ] || die_usage "$SUB needs a setting name" "fm-settings.sh $SUB <name>$( [ "$SUB" = get ] || echo ' <value>')" ;;
esac
if [ "$SUB" = validate ] && [ "$HAVE_VALUE" -eq 0 ]; then
  die_usage "validate needs a value" "fm-settings.sh validate <name> <value>"
fi
if [ "$SUB" = set ]; then
  if [ "$OPT_UNSET" -eq 1 ] && [ "$HAVE_VALUE" -eq 1 ]; then
    die_usage "give either a value or --unset, not both"
  elif [ "$OPT_UNSET" -eq 0 ] && [ "$HAVE_VALUE" -eq 0 ]; then
    die_usage "set needs a value or --unset" "fm-settings.sh set <name> <value> [--dry-run]"
  fi
fi
if [ "$HAVE_VALUE" -eq 1 ] && [ "$VALUE" = - ]; then
  VALUE=$(cat; printf x)
  VALUE=${VALUE%x}
fi

# --- catalog --------------------------------------------------------------
# Template entries carry one <param> placeholder in name and file.
# resolve <name>: print the matching catalog entry with the param substituted
# (name, file, param), or nothing.
resolve() {
  jq -c --arg n "$1" "$RESOLVE_JQ"' resolve($n) // empty' "$CATALOG"
}

# Registered project names (data/projects.md "- <name> ..." rows), read once.
PROJECTS=()
PROJECTS_READ=0
load_projects() {
  [ "$PROJECTS_READ" -eq 0 ] || return 0
  PROJECTS_READ=1
  [ -f "$REGISTRY" ] || return 0
  local p
  while IFS= read -r p; do PROJECTS+=("$p"); done < <(awk '/^- / {
      s = substr($0, 3); i = index(s, " ["); j = index(s, " - ");
      k = (i && (!j || i < j)) ? i : j; if (k) s = substr(s, 1, k - 1); if (s != "") print s }' "$REGISTRY")
}
is_registered() {  # <name>
  local p
  load_projects
  for p in "${PROJECTS[@]+"${PROJECTS[@]}"}"; do [ "$p" != "$1" ] || return 0; done
  return 1
}

param_ok() {  # <entry-json>: is the substituted param safe and known?
  local store p
  store=$(jq -r '.store // "config"' <<<"$1")
  p=$(jq -r '.param // empty' <<<"$1")
  [ -n "$p" ] || return 0
  case "$p" in *$'\n'*|*/*|.|..) return 1 ;; esac
  if [ "$store" = registry ]; then
    is_registered "$p"
  else
    [[ "$p" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
  fi
}

# --- reading current values -----------------------------------------------
# read_state <name> <type> <file> <store> <param>: set RV_STATE to one of
# absent, present, redacted, unreadable, or template, and RV_VALUE to the
# current value (flags read on/off; secrets are never read).
read_state() {
  local name=$1 type=$2 file=$3 store=$4 param=$5 path raw out
  RV_STATE=absent
  RV_VALUE=
  if [[ "$name" == *"<"*">"* ]]; then RV_STATE=template; return 0; fi
  if [ "$store" = registry ]; then
    is_registered "$param" || return 0
    if [ "${name##*.}" = mode ]; then
      out=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-project-mode.sh" --raw "$param" 2>/dev/null)
      RV_VALUE=${out%% *}
    else
      out=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-project-mode.sh" "$param" 2>/dev/null)
      RV_VALUE=${out##* }
    fi
    if [ -n "$RV_VALUE" ]; then RV_STATE=present; else RV_STATE=unreadable; fi
    return 0
  fi
  if [ "$store" = data ]; then
    path="$DATA/${file#data/}"
    if [ "$name" = queue-order ]; then
      if [ -L "$path" ] || { [ -e "$path" ] && { [ ! -f "$path" ] || [ ! -r "$path" ]; }; }; then
        RV_STATE=unreadable
        return 0
      fi
      if [ ! -e "$path" ]; then
        RV_STATE=absent
        return 0
      fi
      if raw=$(fm_queue_order_active "$FM_HOME" "$DATA" "$CONFIG" 2>/dev/null); then
        RV_STATE=present
        RV_VALUE=$raw
      else
        RV_STATE=unreadable
      fi
      return 0
    fi
  else
    path="$CONFIG/${file#config/}"
  fi
  case "$type" in
    flag)
      if [ -e "$path" ] || [ -L "$path" ]; then RV_STATE=present; RV_VALUE=on; else RV_VALUE=off; fi ;;
    secret)
      if [ -e "$path" ] || [ -L "$path" ]; then RV_STATE=redacted; fi ;;
    directory)
      if [ -d "$path" ]; then
        RV_STATE=present
        RV_VALUE=$(find "$path" -mindepth 1 -maxdepth 1 ! -name '.*' 2>/dev/null | sed 's|.*/||' | LC_ALL=C sort)
      fi ;;
    *)
      if [ -f "$path" ] && [ -r "$path" ]; then
        RV_STATE=present
        raw=$(cat -- "$path" 2>/dev/null; printf x)
        raw=${raw%x}
        case "$type" in
          enum|int|text)
            raw=${raw#"${raw%%[![:space:]]*}"}
            raw=${raw%%$'\n'*}
            raw=${raw%"${raw##*[![:space:]]}"}
            ;;
          *) raw=${raw%$'\n'} ;;
        esac
        case "$name" in
          rex-tint|rex-status-marks|osc7501-status)
            raw=$(awk '$1 != "" && $1 !~ /^#/ { print tolower($1); exit }' "$path")
            [ -n "$raw" ] || RV_STATE=absent ;;
        esac
        RV_VALUE=$raw
      elif [ -e "$path" ] || [ -L "$path" ]; then
        RV_STATE=unreadable
      fi ;;
  esac
}

# The catalog lookup shared by resolve and describe: match a concrete name to
# its entry, substituting a template's one <param> into name and file.
RESOLVE_JQ='
def resolve($n):
  first(.settings[] as $e
    | if ($e.name | test("<[a-z]+>")) then
        ($e.name | capture("^(?<pre>[^<]*)<[a-z]+>(?<suf>.*)$")) as $t
        | if ($n | startswith($t.pre)) and ($n | endswith($t.suf))
             and (($n | length) > ($t.pre | length) + ($t.suf | length)) then
            ($n[($t.pre | length):(($n | length) - ($t.suf | length))]) as $p
            | $e + {template_name: $e.name, name: $n, param: $p,
                    file: ($e.file | sub("<[a-z]+>"; $p))}
          else empty end
      elif $e.name == $n then $e
      else empty end) // null;'

# describe_many <reveal> <name> <state> <value> ...: print a JSON array with the
# full public view of each named setting, in one jq call. <reveal> 1 shows a
# confidential setting's value; 0 redacts it.
describe_many() {
  local reveal=$1
  shift
  jq -c --slurpfile cat "$CATALOG" --arg inherited "$INHERITED" --argjson reveal "$reveal" -n "$RESOLVE_JQ"'
    ($inherited | split("\n")) as $inh
    | $ARGS.positional as $a
    | [range(0; $a | length; 3) as $i
       | ($cat[0] | resolve($a[$i])) as $e
       | (($e.confidential // false) and $reveal == 0 and $a[$i + 1] == "present") as $hide
       | (if $hide then "redacted" else $a[$i + 1] end) as $s | ($a[$i + 2]) as $v
       | ($e.type) as $t
       | (if ($s | IN("present")) then $v else null end) as $val
       | {name: $e.name, file: $e.file, group: $e.group, type: $t}
         + (if $e.values then {values: $e.values} else {} end)
         + (if $e.min != null then {min: $e.min} else {} end)
         + (if $e.max != null then {max: $e.max} else {} end)
         + (if $e.pattern then {pattern: $e.pattern} else {} end)
         + {default: $e.default, applies: $e.applies, captain: ($e.captain // false),
            settable: ((($t | IN("secret", "directory", "internal")) or ($e.hand_only // false)) | not),
            present: ($s | IN("present", "redacted", "unreadable")),
            value: (if $t == "flag" then $v else $val end),
            effective: (if $t == "flag" then $v elif $s == "present" then $v elif $hide then null else $e.default end),
            inherited: ($inh | index($e.file) != null),
            description: $e.description, section: $e.section}
         + (if $e.confidential then {confidential: true} else {} end)
         + (if $s == "template" then {template: true} else {} end)
         + (if $s == "redacted" then {redacted: true} else {} end)
         + (if $s == "unreadable" then {unreadable: true} else {} end)]' --args "$@"
}


# --- validation -----------------------------------------------------------
# validate_value <entry-json> <value>: print a refusal reason, or nothing.
validate_value() {
  local e=$1 v=$2 type min max pat nl=$'\n'
  type=$(jq -r .type <<<"$e")
  case "$type" in
    secret) echo "is a secret and is never written through fm-settings; edit the file by hand"; return ;;
    directory) echo "is a directory managed by its own command, not fm-settings"; return ;;
    internal) echo "is maintained by firstmate itself and is not a captain choice"; return ;;
  esac
  if [ "$(jq -r '.hand_only // false' <<<"$e")" = true ]; then
    echo "is written by hand only; see its section in docs/configuration.md"; return
  fi
  case "$type" in
    flag|enum|int|text)
      case "$v" in *"$nl"*) echo "must be a single line"; return ;; esac
      case "$v" in [[:space:]]*|*[[:space:]]) echo "must not start or end with whitespace"; return ;; esac
      if [ "$(printf '%s' "$v" | LC_ALL=C tr -d '[:cntrl:]')" != "$v" ]; then echo "must not contain control characters"; return; fi ;;
    *)
      if [ "$(printf '%s' "$v" | LC_ALL=C tr -d '\001-\010\013-\037\177'; printf x)" != "${v}x" ]; then echo "must not contain control characters other than newline and tab"; return; fi
      [ "${#v}" -le 65536 ] || { echo "is longer than 65536 characters"; return; } ;;
  esac
  case "$type" in
    flag) case "$v" in on|off) : ;; *) echo "must be on or off"; return ;; esac ;;
    enum)
      jq -e --arg v "$v" '.values | index($v) != null' <<<"$e" >/dev/null \
        || { echo "must be one of: $(jq -r '.values | join(", ")' <<<"$e")"; return; } ;;
    int)
      [[ "$v" =~ ^(0|[1-9][0-9]{0,14})$ ]] || { echo "must be a whole number without leading zeros"; return; }
      min=$(jq -r '.min // empty' <<<"$e"); max=$(jq -r '.max // empty' <<<"$e")
      if [ -n "$min" ] && [ "$v" -lt "$min" ]; then echo "must be at least $min"; return; fi
      if [ -n "$max" ] && [ "$v" -gt "$max" ]; then echo "must be at most $max"; return; fi ;;
    text)
      [ -n "$v" ] || { echo "must not be empty; use --unset to remove the setting"; return; }
      [ "${#v}" -le 4096 ] || { echo "is longer than 4096 characters"; return; }
      pat=$(jq -r '.pattern // empty' <<<"$e")
      if [ -n "$pat" ] && ! [[ "$v" =~ $pat ]]; then echo "must match $pat"; return; fi ;;
    json)
      printf '%s' "$v" | jq -es 'length == 1' >/dev/null 2>&1 || { echo "must be valid JSON, exactly one document"; return; } ;;
    lines)
      pat=$(jq -r '.line_pattern // empty' <<<"$e")
      [ -z "$pat" ] || jq -en --arg v "$v" --arg p "$pat" '$v | rtrimstr("\n") | split("\n") | all(.[]; test($p))' >/dev/null \
        || { echo "has a line that does not match $pat"; return; } ;;
  esac
}

# run_reader <base> <tmp> <rel>: run the reader of config file <base> over
# <tmp>/<base>, returning nonzero with the refusal on stderr. It is a function
# because stock macOS Bash 3.2 cannot parse a case inside a command substitution.
run_reader() {
  local base=$1 tmp=$2 rel=$3 problem
  case "$base" in
    claude-account|pi-account)
      # The launch resolver: the pin's format, and that its directory exists.
      # shellcheck source=bin/fm-worker-account-lib.sh
      . "$SCRIPT_DIR/fm-worker-account-lib.sh" \
        && fm_worker_account_resolve "${base%-account}" "$tmp" "$rel" >/dev/null ;;
    crew-dispatch.json)
      # shellcheck source=bin/fm-crew-dispatch-lib.sh
      . "$SCRIPT_DIR/fm-crew-dispatch-lib.sh" \
        && problem=$(fm_crew_dispatch_problem "$tmp/$base" "$CONFIG" "$FM_HOME/.env" "${TYPESAFE_API_KEY:-}") \
        && { [ -z "$problem" ] || { echo "$problem" >&2; false; }; } ;;
    claude-accounts|codex-accounts)
      # shellcheck source=bin/fm-worker-account-lib.sh
      . "$SCRIPT_DIR/fm-worker-account-lib.sh" && fm_worker_account_list "${base%-accounts}" "$tmp" >/dev/null ;;
    omp-profile)
      # shellcheck source=bin/fm-omp-profile-lib.sh
      . "$SCRIPT_DIR/fm-omp-profile-lib.sh" && fm_omp_profile_read "$tmp/$base" >/dev/null ;;
    dispatch-credential-sources.json)
      # shellcheck source=bin/fm-credential-source-lib.sh
      . "$SCRIPT_DIR/fm-credential-source-lib.sh" && fm_credsrc_check "$tmp/$base" typesafe openrouter ;;
    watched-tools.json)
      # shellcheck source=bin/fm-watched-tools-lib.sh
      . "$SCRIPT_DIR/fm-watched-tools-lib.sh" || return 1
      problem=$(fm_watched_tools_problem "$tmp/$base")
      [ -n "$problem" ] || problem=$(fm_watched_tools_announce_problem "$tmp/$base")
      [ -z "$problem" ] || { echo "$problem" >&2; false; } ;;
    notes-audit.json)
      FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$tmp" "$SCRIPT_DIR/fm-notes-audit.sh" profile >/dev/null ;;
    read-repetition.json)
      # The policy is TypeScript, so its reader needs a node that strips types
      # (22.18+ or 23.6+). A tiny TypeScript probe proves that first. Only a
      # missing node or a failed probe means the check cannot run (exit 3,
      # which check_reader reports as a note); any failure of the policy itself
      # is a refusal like any other reader's.
      local policy="$SCRIPT_DIR/../.pi/extensions/lib/fm-primary-read-repetition-policy.ts" probe_err
      if ! command -v node >/dev/null 2>&1; then echo "node is not on PATH" >&2; return 3; fi
      printf '%s\n' 'const probe: number = 1;' 'export default probe;' > "$tmp/fm-strip-probe.ts"
      if ! probe_err=$(NODE_NO_WARNINGS=1 node --input-type=module \
          -e 'await import((await import("node:url")).pathToFileURL(process.argv[1]).href)' \
          "$tmp/fm-strip-probe.ts" 2>&1 >/dev/null); then
        # Name the type-stripping cause, not whatever stack line came first.
        printf '%s\n' "$probe_err" | grep -m1 -E 'ERR_UNKNOWN_FILE_EXTENSION|ERR_UNSUPPORTED|strip-types|[Tt]ype[ -]?[Ss]tripping' >&2 \
          || printf '%s\n' "${probe_err%%$'\n'*}" >&2
        return 3
      fi
      NODE_NO_WARNINGS=1 node --input-type=module -e '
        import { readFileSync } from "node:fs";
        import { pathToFileURL } from "node:url";
        const [policy, file] = process.argv.slice(1);
        try {
          (await import(pathToFileURL(policy).href)).readLimits(JSON.parse(readFileSync(file, "utf8")));
        } catch (error) {
          console.error(error.message);
          process.exit(1);
        }' "$policy" "$tmp/$base" ;;
    crew-exclude-tools)
      # shellcheck source=bin/fm-exclude-tools-lib.sh
      . "$SCRIPT_DIR/fm-exclude-tools-lib.sh" && fm_exclude_tools_names "$tmp" >/dev/null ;;
    supervision-host)
      # shellcheck source=bin/fm-supervision-engine-lib.sh
      . "$SCRIPT_DIR/fm-supervision-engine-lib.sh" && fm_supervision_host_config "$tmp" claude \
        && { [ -z "$FM_SUPERVISION_ENGINE_PROBLEM" ] || { echo "$FM_SUPERVISION_ENGINE_PROBLEM" >&2; false; }; } ;;
    secondmate-harness)
      FM_CONFIG_OVERRIDE="$tmp" "$SCRIPT_DIR/fm-harness.sh" secondmate >/dev/null && secondmate_harnesses_ok "$tmp/$base" ;;
    project-capacity)
      # shellcheck source=bin/fm-project-capacity-lib.sh
      . "$SCRIPT_DIR/fm-project-capacity-lib.sh" && { fm_project_capacity_lookup "$tmp" "" || { echo "$FM_PROJECT_CAPACITY_ERROR" >&2; false; }; } ;;
  esac
}

# check_reader <entry>: run the parser firstmate reads this file with over the
# candidate content, and print a refusal reason when that parser rejects it.
check_reader() {
  local e=$1 rel base tmp err rc
  rel=$(jq -r .file <<<"$e")
  base=${rel##*/}
  case "$base" in
    claude-account|pi-account|claude-accounts|codex-accounts|omp-profile|crew-exclude-tools|supervision-host|secondmate-harness|project-capacity) ;;
    crew-dispatch.json|dispatch-credential-sources.json|watched-tools.json|notes-audit.json|read-repetition.json) ;;
    *) return 0 ;;
  esac
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-settings.XXXXXX") || { echo "cannot create a temporary directory"; return; }
  new_value "$e"
  printf '%s' "$NEW_BYTES" > "$tmp/$base"
  err=$(run_reader "$base" "$tmp" "$rel" 2>&1) && rc=0 || rc=$?
  err=${err%%$'\n'*}
  err=${err//"$tmp/$base"/$rel}
  err=${err//"$tmp"/config}
  if [ "$rc" -eq 3 ] && [ "$base" = read-repetition.json ]; then
    echo "${NOTE_MARK}reader unavailable (${err:-node cannot load the TypeScript reader}); the content was not checked by its reader"
  elif [ "$rc" -ne 0 ]; then
    echo "is refused by its reader: ${err:-the content is not in the documented format}"
  fi
  rm -rf -- "$tmp"
}

# secondmate_harnesses_ok <file>: every harness config/secondmate-harness names
# (the first line alone in a file with no "mate <id>:" override, as
# bin/fm-harness.sh reads it) must be "default" or a verified adapter that can
# run a secondmate.
secondmate_harnesses_ok() {
  local h
  # shellcheck source=bin/fm-control-lib.sh
  . "$SCRIPT_DIR/fm-control-lib.sh" || return 1
  while IFS= read -r h; do
    [ "$h" = default ] || fm_control_harness_supports_kind "$h" secondmate || {
      echo "harness '$h' is not a verified adapter that can run a secondmate" >&2
      return 1
    }
  done < <(awk '
    { sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, "") }
    $0 == "" || /^#/ { next }
    { n++; line[n] = $0; if ($0 ~ /^mate[ \t]+[^: \t]+[ \t]*:/) over = 1 }
    END {
      for (i = 1; i <= (over ? n : (n ? 1 : 0)); i++) {
        l = line[i]; sub(/^mate[ \t]+[^: \t]+[ \t]*:[ \t]*/, "", l)
        split(l, t, /[ \t]+/); print t[1]
      }
    }' "$1")
}

# check_pair: refuse a change that leaves two files firstmate refuses together.
check_pair() {
  case "$NAME:$OPT_UNSET" in
    claude-account:0) [ ! -e "$CONFIG/claude-accounts" ] || echo "cannot be set while config/claude-accounts is present" ;;
    claude-accounts:0) [ ! -e "$CONFIG/claude-account" ] || echo "cannot be set while config/claude-account is present" ;;
    launch-env-tmux-session:0) [ -e "$CONFIG/launch-env-allowlist" ] || echo "requires config/launch-env-allowlist" ;;
    launch-env-allowlist:1) [ ! -e "$CONFIG/launch-env-tmux-session" ] || echo "cannot be unset while config/launch-env-tmux-session is present" ;;
  esac
}

# --- registry rewriting ---------------------------------------------------
# registry_rewrite <project> <field: mode|yolo> <value> [tokens-only: 0|1]:
# print data/projects.md with only that project's bracket tokens changed (or,
# with tokens-only=1, print just the resulting bracket words); exit 1 if the
# project is absent.
registry_rewrite() {
  awk -v n="$1" -v field="$2" -v val="$3" -v tokens_only="${4:-0}" '
    BEGIN { found = 0 }
    {
      prefix = "- " n; plen = length(prefix)
      if (found || substr($0, 1, plen) != prefix) { if (!tokens_only) print; next }
      after = substr($0, plen + 1)
      if (after != "" && substr(after, 1, 2) != " [" && substr(after, 1, 3) != " - ") { if (!tokens_only) print; next }
      found = 1; tokens = ""; rest = after
      if (substr(after, 1, 2) == " [") {
        c = index(after, "]")
        tokens = substr(after, 3, c - 3); rest = substr(after, c + 1)
      }
      k = split(tokens, t, " "); out = ""; have_mode = 0
      for (i = 1; i <= k; i++) {
        tok = t[i]
        if (tok == "") continue
        if (tok == "+yolo") { if (field == "yolo") continue }
        else if (index(tok, "=") == 0 && !have_mode) {
          have_mode = 1
          if (field == "mode") tok = val
        }
        out = out (out == "" ? "" : " ") tok
      }
      if (field == "mode" && !have_mode) out = val (out == "" ? "" : " " out)
      if (field == "yolo" && val == "on") out = out (out == "" ? "" : " ") "+yolo"
      if (tokens_only) { print out; exit 0 }
      print prefix (out == "" ? "" : " [" out "]") rest
    }
    END { exit found ? 0 : 1 }' "$REGISTRY"
}

# --- locking --------------------------------------------------------------
LOCK=
release_lock() { fm_queue_order_unlock; [ -z "$LOCK" ] || rm -rf -- "$LOCK" 2>/dev/null || true; LOCK=; }
acquire_lock() {
  local dir="$DATA/.settings.lock" waited=0 pid
  mkdir -p "$DATA" || return 1
  while ! mkdir "$dir" 2>/dev/null; do
    pid=$(cat "$dir/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf -- "$dir"; continue
    fi
    [ "$waited" -lt 100 ] || return 1
    sleep 0.1; waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$dir/pid"
  LOCK=$dir
  trap release_lock EXIT
}

# --- commands -------------------------------------------------------------
home_disp=${FM_HOME/#$HOME/\~}

# state_args <name> <type> <file> <store> <param>: append the describe_many
# triple for one concrete or template setting to ARGS.
ARGS=()
state_args() {
  read_state "$@"
  ARGS+=("$1" "$RV_STATE" "$RV_VALUE")
}

cmd_list() {
  local n type file store p ids=() d json self=${SELF/#$HOME/\~}
  load_projects
  if [ -d "$CONFIG/secondmate-accounts" ]; then
    for d in "$CONFIG/secondmate-accounts"/*/; do
      [ -d "$d" ] || continue
      d=${d%/}; d=${d##*/}
      [[ "$d" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && ids+=("$d")
    done
  fi
  while IFS=$'\t' read -r n type file store; do
    state_args "$n" "$type" "$file" "$store" ""
    [[ "$n" == *"<"*">"* ]] || continue
    if [ "$store" = registry ]; then
      for p in "${PROJECTS[@]+"${PROJECTS[@]}"}"; do
        state_args "${n%%<*}$p${n#*>}" "$type" "${file%%<*}$p${file#*>}" "$store" "$p"
      done
    else
      for p in "${ids[@]+"${ids[@]}"}"; do
        state_args "${n%%<*}$p${n#*>}" "$type" "${file%%<*}$p${file#*>}" "$store" "$p"
      done
    fi
  done < <(jq -r '.settings[] | [.name, .type, .file, (.store // "config")] | @tsv' "$CATALOG")
  json=$(describe_many 0 "${ARGS[@]+"${ARGS[@]}"}" | jq -c --arg home "$home_disp" --arg bin "$self" \
    --argjson now "$NOW" '
    {schema: "fm-settings.list.v1", bin: $bin,
     description: "Read and change this firstmate home'"'"'s documented settings",
     home: $home, generated: $now,
     count: length, configured: (map(select(.present)) | length),
     groups: (map(.group) | unique), settings: .}')
  if [ "$TOON" -eq 1 ]; then
    json=$(jq -c '.settings |= map({name, file, group, type,
        allowed: (if .values then (.values | join("|")) elif .type == "flag" then "on|off"
                  elif .type == "int" then "\(.min // 0)-\(.max // "")" else .type end),
        value, default, applies, present, captain, settable, inherited,
        confidential: (.confidential // false), redacted: (.redacted // false), description})
      | . + {help: ["Run `fm-settings.sh get <name>` for one setting",
                    "Run `fm-settings.sh set <name> <value> --dry-run` to check a change"]}' <<<"$json")
  fi
  emit_raw "$json"
}

# entry_state <entry-json>: read_state for one resolved entry.
entry_state() {
  read_state "$(jq -r .name <<<"$1")" "$(jq -r .type <<<"$1")" "$(jq -r .file <<<"$1")" \
    "$(jq -r '.store // "config"' <<<"$1")" "$(jq -r '.param // ""' <<<"$1")"
}

# resolve_entry: set ENTRY to the catalog entry for NAME, or print the error
# and exit (never call it in a command substitution).
ENTRY=
resolve_entry() {
  local e
  case "$NAME" in
    *"<"*">"*) err 1 "'$NAME' is a template; name a concrete setting" "run \`fm-settings.sh list\` for the concrete names" ;;
  esac
  e=$(resolve "$NAME")
  [ -n "$e" ] || err 1 "unknown setting '$NAME'" "run \`fm-settings.sh list\` for every setting name"
  if [ "$(jq -r '.param // empty' <<<"$e")" = "" ] && [[ "$(jq -r .name <<<"$e")" == *"<"*">"* ]]; then
    err 1 "'$NAME' is a template; name a concrete $(jq -r '.name | capture("<(?<p>[a-z]+)>").p' <<<"$e")" \
      "run \`fm-settings.sh list\` for the concrete names"
  fi
  param_ok "$e" || err 1 "unknown or unsafe name in '$NAME'" "run \`fm-settings.sh list\` for every setting name"
  ENTRY=$e
  # A single-line value read from stdin arrives with its final newline.
  case "$(jq -r .type <<<"$e")" in
    flag|enum|int|text) VALUE=${VALUE%$'\n'} ;;
  esac
}

cmd_get() {
  local e
  resolve_entry
  e=$ENTRY
  entry_state "$e"
  emit_raw "$(describe_many "$OPT_CAPTAIN" "$NAME" "$RV_STATE" "$RV_VALUE" | jq -c --argjson now "$NOW" --arg home "$home_disp" \
    '{schema: "fm-settings.get.v1", home: $home, generated: $now, setting: .[0]}')"
}

# A check result starting with NOTE_MARK is not a refusal but a note that a
# reader could not run (see run_check).
NOTE_MARK='note: '

# check <entry>: print a refusal reason for VALUE (or --unset), a NOTE_MARK
# line, or nothing.
check() {
  local e=$1 reason store
  store=$(jq -r '.store // "config"' <<<"$e")
  if is_inherited "$(jq -r .file <<<"$e")"; then
    echo "is inherited from the primary home; change it there"; return
  fi
  if [ "$OPT_UNSET" -eq 1 ]; then
    if [ "$(jq -r '(.type | IN("secret", "directory", "internal")) or (.hand_only // false)' <<<"$e")" = true ]; then
      validate_value "$e" ""
    fi
    [ "$store" != registry ] || echo "cannot be unset; set a value instead"
    check_pair
    return
  fi
  reason=$(validate_value "$e" "$VALUE")
  [ -z "$reason" ] || { echo "$reason"; return; }
  if [ "$store" = registry ]; then check_registry "$e"; return; fi
  if [ "$NAME" = queue-order ]; then
    fm_queue_order_validate "$FM_HOME" "$DATA" "$CONFIG" "$VALUE" || true
    return
  fi
  local note=
  reason=$(check_reader "$e")
  case "$reason" in "$NOTE_MARK"*) note=$reason; reason= ;; esac
  [ -z "$reason" ] || { echo "$reason"; return; }
  reason=$(check_pair)
  [ -z "$reason" ] || { echo "$reason"; return; }
  [ -z "$note" ] || echo "$note"
}

# run_check <entry>: run check, setting REASON (a refusal, or empty) and
# READER_NOTE (why a reader could not run, or empty).
run_check() {
  local out
  out=$(check "$1")
  REASON=$out
  READER_NOTE=
  case "$out" in "$NOTE_MARK"*) READER_NOTE=${out#"$NOTE_MARK"}; REASON= ;; esac
}

# check_registry <entry>: prove bin/fm-project-mode.sh accepts the rewritten
# registry and resolves the project to the requested value.
check_registry() {
  local e=$1 p field tmp got rc
  p=$(jq -r .param <<<"$e")
  field=${NAME##*.}
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-settings.XXXXXX") || { echo "cannot create a temporary directory"; return; }
  if ! registry_rewrite "$p" "$field" "$VALUE" > "$tmp/projects.md"; then
    rm -rf -- "$tmp"; echo "names a project that is not registered"; return
  fi
  if [ "$field" = mode ]; then
    got=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$tmp" "$SCRIPT_DIR/fm-project-mode.sh" --raw "$p" 2>"$tmp/err"); rc=$?
    got=${got%% *}
  else
    got=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$tmp" "$SCRIPT_DIR/fm-project-mode.sh" "$p" 2>"$tmp/err"); rc=$?
    got=${got##* }
    [ "$rc" -ne 0 ] || [ "$got" = "$VALUE" ] || rc=3
  fi
  [ "$rc" -eq 0 ] || echo "is refused by the project registry: $(head -n 1 "$tmp/err" | sed 's/^refused: //')"
  rm -rf -- "$tmp"
}

cmd_validate() {
  local e reason captain
  resolve_entry
  e=$ENTRY
  run_check "$e"
  reason=$REASON
  captain=$(jq -r '.captain // false' <<<"$e")
  if [ -z "$reason" ] && [ "$captain" = true ] && [ "$OPT_CAPTAIN" -eq 0 ]; then
    reason="is captain-only and changes only with --captain"
  fi
  if [ -n "$reason" ]; then
    emit_raw "$(jq -cn --arg n "$NAME" --arg r "$reason" --argjson c "$captain" \
      '{schema:"fm-settings.validate.v1", name:$n, valid:false, reason:$r, captain:$c}')"
    exit 1
  fi
  emit_raw "$(jq -cn --arg n "$NAME" --argjson c "$captain" --arg rn "$READER_NOTE" \
    '{schema:"fm-settings.validate.v1", name:$n, valid:true, captain:$c}
     + (if $rn == "" then {} else {reader_note: $rn} end)')"
}

# new_value <entry>: set NEW_JSON (the logical value a later get would read,
# null when absent) and NEW_BYTES (the exact file content; unset when absent).
new_value() {
  local e=$1 type on
  type=$(jq -r .type <<<"$e")
  NEW_BYTES=
  NEW_ABSENT=0
  if [ "$OPT_UNSET" -eq 1 ] || { [ "$type" = flag ] && [ "$VALUE" = off ]; }; then
    NEW_ABSENT=1
    if [ "$type" = flag ]; then NEW_JSON='"off"'; else NEW_JSON=null; fi
    return
  fi
  case "$type" in
    flag)
      on=$(jq -r '.on_value // ""' <<<"$e")
      NEW_BYTES=${on:+$on$'\n'}
      NEW_JSON='"on"' ;;
    enum|int|text)
      NEW_BYTES="$VALUE"$'\n'
      NEW_JSON=$(jq -cn --arg v "$VALUE" '$v') ;;
    *)
      if [ "$NAME" = queue-order ] && [ -z "${VALUE%$'\n'}" ]; then
        NEW_BYTES=
        NEW_JSON='""'
      else
        NEW_BYTES=$VALUE
        if [ -n "$VALUE" ]; then
          case "$VALUE" in *$'\n') ;; *) NEW_BYTES="$VALUE"$'\n' ;; esac
        fi
        NEW_JSON=$(jq -cn --arg v "${VALUE%$'\n'}" '$v')
      fi ;;
  esac
}

audit() {  # <setting> <file> <old-json> <new-json> <confidential>
  local actor=${OPT_ACTOR:-$(id -un 2>/dev/null || echo unknown)} line
  line=$(jq -cn --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$1" --arg f "$2" \
    --argjson o "$3" --argjson n "$4" --arg a "$actor" --argjson c "$([ "$OPT_CAPTAIN" -eq 1 ] && echo true || echo false)" \
    --argjson conf "$5" '
    {time:$t, setting:$s, file:$f}
    + (if $conf then {confidential: true} else {old:$o, new:$n} end)
    + {actor:$a, captain:$c}') || return 1
  (umask 077 && printf '%s\n' "$line" >> "$DATA/settings-audit.jsonl")
}

backup() {  # <path> <file-label>: copy the previous file aside; print the backup path
  local src=$1 label=$2 dir="$DATA/settings-backups" stamp dest i=0
  (umask 077 && mkdir -p "$dir") || return 1
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  dest="$dir/${label//\//__}.$stamp"
  while [ -e "$dest" ]; do i=$((i + 1)); dest="$dir/${label//\//__}.$stamp.$i"; done
  if ! (umask 077 && cp -- "$src" "$dest" && chmod 600 "$dest"); then rm -f -- "$dest"; return 1; fi
  printf '%s\n' "$dest"
}

write_atomic() {  # <path> <content>: replace by rename, keeping an existing file's mode
  local path=$1 tmp
  mkdir -p "$(dirname "$path")" || return 1
  tmp=$(mktemp "$(dirname "$path")/.fm-settings.XXXXXX") || return 1
  if [ -f "$path" ]; then
    cp -p -- "$path" "$tmp" || { rm -f -- "$tmp"; return 1; }
  else
    chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp" || { rm -f -- "$tmp"; return 1; }
  fi
  if printf '%s' "$2" > "$tmp" && mv -f -- "$tmp" "$path"; then return 0; fi
  rm -f -- "$tmp"; return 1
}

cmd_set() {
  local e reason captain store type path file old_json bak='' changed applies content
  local proj lists_rc delivery plan_out plan_msg
  resolve_entry
  e=$ENTRY
  run_check "$e"
  reason=$REASON
  [ -z "$reason" ] || err 1 "refused: $NAME $reason" "run \`fm-settings.sh get $NAME\` for its type and allowed values"
  captain=$(jq -r '.captain // false' <<<"$e")
  if [ "$captain" = true ] && [ "$OPT_CAPTAIN" -eq 0 ]; then
    err 1 "refused: $NAME is captain-only" "pass --captain only on the captain's own instruction"
  fi
  store=$(jq -r '.store // "config"' <<<"$e")
  type=$(jq -r .type <<<"$e")
  applies=$(jq -r .applies <<<"$e")
  file=$(jq -r .file <<<"$e")
  if [ "$store" = registry ]; then
    path=$REGISTRY
  elif [ "$store" = data ]; then
    path="$DATA/${file#data/}"
    if [ -L "$path" ]; then err 1 "refused: $file is a symlink; edit it by hand"; fi
    if [ -e "$path" ] && [ ! -f "$path" ]; then err 1 "refused: $file is not a regular file"; fi
  else
    path="$CONFIG/${file#config/}"
    if [ -L "$path" ]; then err 1 "refused: $file is a symlink; edit it by hand"; fi
    if [ -e "$path" ] && [ ! -f "$path" ]; then err 1 "refused: $file is not a regular file"; fi
  fi

  # Read the old value under the lock, so the backup and audit line match it.
  if [ "$OPT_DRY" -eq 0 ]; then
    acquire_lock || err 1 "another settings change holds the lock; try again"
    if [ "$NAME" = queue-order ]; then
      fm_queue_order_lock "$DATA" || err 1 "another queue-order change holds the lock; try again"
      if [ "$OPT_UNSET" -eq 0 ]; then
        reason=$(fm_queue_order_validate "$FM_HOME" "$DATA" "$CONFIG" "$VALUE") \
          || err 1 "refused: $NAME $reason" "run \`fm-settings.sh get $NAME\` for its type and allowed values"
      fi
    fi
  fi
  entry_state "$e"
  case "$RV_STATE" in
    unreadable) err 1 "refused: the current $file cannot be read" ;;
    present) old_json=$(jq -cn --arg v "$RV_VALUE" '$v') ;;
    *) if [ "$type" = flag ]; then old_json='"off"'; else old_json=null; fi ;;
  esac
  if [ "$store" = registry ]; then
    NEW_JSON=$(jq -cn --arg v "$VALUE" '$v')
  else
    new_value "$e"
  fi
  if [ "$old_json" = "$NEW_JSON" ]; then changed=false; else changed=true; fi

  result() {  # <changed> <dry> [backup]
    emit_raw "$(jq -cn --arg n "$NAME" --arg f "$file" --argjson o "$old_json" --argjson v "$NEW_JSON" \
      --argjson ch "$1" --argjson dry "$2" --arg b "${3:-}" --arg ap "$applies" --argjson now "$NOW" \
      --arg rn "$READER_NOTE" '
      {schema: "fm-settings.set.v1", generated: $now, name: $n, file: $f, changed: $ch, dry_run: $dry,
       old: $o, new: $v, applies: $ap}
      + (if $b == "" then {} else {backup: $b} end)
      + (if $rn == "" then {} else {reader_note: $rn} end)
      + (if $ch | not then {note: "already set; no change"} else {} end)')"
  }
  if [ "$changed" = false ]; then result false "$([ "$OPT_DRY" -eq 1 ] && echo true || echo false)"; exit 0; fi
  lists_rc=1
  if [ "$store" = registry ]; then
    lists_rc=0
    fm_plan_lists_estate "$FM_HOME" "$DATA" >/dev/null 2>&1 || lists_rc=$?
    if [ "$lists_rc" -eq 2 ]; then
      err 1 "$FM_PLAN_LISTS_ERROR; nothing changed"
    fi
  fi
  if [ "$OPT_DRY" -eq 1 ]; then result true true; exit 0; fi

  if [ "$store" = registry ]; then
    proj=$(jq -r .param <<<"$e")
    if [ "$lists_rc" -eq 0 ]; then
      delivery=$(registry_rewrite "$proj" "${NAME##*.}" "$VALUE" 1) \
        || err 1 "refused: project '$proj' is not registered"
      command -v work-axi >/dev/null 2>&1 \
        || err 1 "work-axi not found; cannot update project '$proj' in the Plan for $FM_PLAN_LISTS_ESTATE"
      if ! plan_out=$(work-axi project set "$proj" --home "$FM_PLAN_LISTS_ESTATE" --delivery "$delivery" 2>&1); then
        plan_msg=$(printf '%s\n' "$plan_out" | sed -n '/[^[:space:]]/{p;q;}' | cut -c1-300)
        err 1 "work-axi refused to update project '$proj' for $FM_PLAN_LISTS_ESTATE${plan_msg:+: $plan_msg}"
      fi
    else
      content=$(registry_rewrite "$proj" "${NAME##*.}" "$VALUE" && printf x) \
        || err 1 "refused: project '$proj' is not registered"
      content=${content%x}
      bak=$(backup "$path" "$file") || err 1 "could not back up $file; nothing changed"
      write_atomic "$path" "$content" || err 1 "could not write $file; nothing changed"
    fi
  else
    if [ -e "$path" ]; then
      bak=$(backup "$path" "$file") || err 1 "could not back up $file; nothing changed"
    fi
    if [ "$NEW_ABSENT" -eq 1 ]; then
      rm -f -- "$path" || err 1 "could not remove $file" "the previous file is kept at $bak"
    else
      write_atomic "$path" "$NEW_BYTES" || err 1 "could not write $file; nothing changed"
    fi
  fi
  audit "$NAME" "$file" "$old_json" "$NEW_JSON" "$(jq -r '.confidential // false' <<<"$e")" \
    || err 1 "changed $file but could not append the audit line" "the previous file is kept at ${bak:-nowhere (it was absent)}"
  release_lock
  result true false "$bak"
}

case "$SUB" in
  list) cmd_list ;;
  get) cmd_get ;;
  validate) cmd_validate ;;
  set) cmd_set ;;
esac
