#!/usr/bin/env bash
# fm-quarterdeck-install.sh - install one Quarterdeck commit, asking first.
#
# Usage: fm-quarterdeck-install.sh [--check] [--installed <commit>] <commit>
#
# <commit> is the full 40-character commit to install. It is cloned and built in
# a temporary directory, and nothing else is touched until both rules pass:
#
#   1. Database version. When the build's work database version is higher than
#      the live database's `user_version`, this home must record the captain's
#      answer `Upgrade the work database to version <N>` on the task
#      `quarterdeck-db-v<N>`. `fm-captain-hold.sh answered-with` reads it.
#   2. Open questions. No open or snoozed captain question or action, on the
#      Quarterdeck page or in this home's backlog, may link a pull request that
#      lies between the installed commit and <commit>. Only link and hold fields
#      are compared, never words.
#
# Anything that cannot be read refuses. An install then backs up the database and
# the installed package under data/quarterdeck-installs/, rehearses the import of
# every fleet home on a copy of the database, checks both rules again, installs,
# restarts the service, and checks the page.
#
# --check      Print the verdict and stop. It builds in the temporary directory
#              and changes nothing else.
# --installed  Name the installed commit when none is recorded. The record is
#              `.fm-installed-commit` inside the installed package, so an install
#              made without this command removes it rather than leaving it stale.
#
# Settings: `repo=<owner>/<name>` (required), `unit=`, `port=`, and `cli=` in
# config/quarterdeck. The database path and the fleet homes are the ones the
# build itself resolves from its environment and its config.json.
#
# Exit: 0 clear or installed, 1 refused or failed, 2 usage. A refusal is one
# `refused: <sentence>` line per reason; a failure after the rules passed is a
# `failed: <sentence>` line on stderr.
# docs/quarterdeck.md "Installing a new version" owns how to ask the captain.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quarterdeck-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-quarterdeck-lib.sh"

usage() { sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
refuse() { printf 'refused: %s\n' "$1"; exit 1; }
failed() { printf 'failed: %s\n' "$1" >&2; exit 1; }
is_commit() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }

CHECK=0 STATED='' COMMIT=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    --installed) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; STATED=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *) [ -z "$COMMIT" ] || { usage >&2; exit 2; }; COMMIT=$1 ;;
  esac
  shift
done
[ -n "$COMMIT" ] || { usage >&2; exit 2; }
is_commit "$COMMIT" || refuse "Name the commit to install by its full 40-character id."
[ -z "$STATED" ] || is_commit "$STATED" || refuse "Name the installed commit by its full 40-character id."

for tool in git gh npm node jq sqlite3 curl systemctl; do
  command -v "$tool" >/dev/null 2>&1 || refuse "Install $tool first, because this command needs it."
done
REPO=$(fm_quarterdeck_conf "$CONFIG" repo)
[[ $REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
  || refuse "Set repo=<owner>/<name> in config/quarterdeck to say where Quarterdeck comes from."
CLI=$(fm_quarterdeck_cli "$CONFIG") \
  || refuse "The Quarterdeck command must be on PATH so open questions can be read."

UNITS=$(fm_quarterdeck_conf "$CONFIG" unit)
UNIT=''
for unit in ${UNITS:-firstmate-quarterdeck-web.service attention-axi-web.service}; do
  if fm_run_timed 10 systemctl --user cat "$unit" >/dev/null 2>&1; then UNIT=$unit; break; fi
done
[ -n "$UNIT" ] || refuse "Set unit= in config/quarterdeck to the installed service that serves Quarterdeck."

NPM_ROOT=$(npm root -g 2>/dev/null)
[ -n "$NPM_ROOT" ] \
  || refuse "npm must be able to say where global packages are installed."
PACKAGE="$NPM_ROOT/firstmate-quarterdeck"
[ -d "$PACKAGE" ] || refuse "Quarterdeck must already be installed, because this command only replaces an installed one."
RECORD="$PACKAGE/.fm-installed-commit"
if [ -e "$RECORD" ]; then
  INSTALLED=$(cat "$RECORD" 2>/dev/null)
  is_commit "$INSTALLED" \
    || refuse "The record of the installed commit cannot be read and must be repaired."
  [ -z "$STATED" ] || [ "$STATED" = "$INSTALLED" ] \
    || refuse "Drop --installed, because the recorded installed commit is $INSTALLED."
else
  INSTALLED=$STATED
  [ -n "$INSTALLED" ] \
    || refuse "No installed commit is recorded, so name it once with --installed <commit>."
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-quarterdeck-install.XXXXXX") \
  || refuse "A temporary directory is needed to build in."
trap 'rm -rf -- "${WORK:?}"' EXIT
SRC="$WORK/src"
LOG="$WORK/log"

show_log() { tail -n 20 "$LOG" >&2; }

gh repo clone "$REPO" "$SRC" -- -q >"$LOG" 2>&1 \
  || { show_log; refuse "The Quarterdeck repository must be readable with gh."; }
git -C "$SRC" checkout -q --detach "$COMMIT" >"$LOG" 2>&1 \
  || refuse "Commit $COMMIT must exist in the Quarterdeck repository."
git -C "$SRC" merge-base --is-ancestor "$INSTALLED" "$COMMIT" 2>/dev/null \
  || refuse "Choose a commit that contains the installed commit $INSTALLED, so the changes between them are known."

# The pull requests the install carries, one lowercase `<owner>/<name>#<n>` each.
COMMITS=$(git -C "$SRC" rev-list "$INSTALLED..$COMMIT") \
  || refuse "The commits since the installed one must be readable."
CARRIED=''
SLUG=$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')
for sha in $COMMITS; do
  numbers=$(gh api --paginate "repos/$REPO/commits/$sha/pulls" --jq '.[].number' 2>"$LOG") \
    || { show_log; refuse "GitHub must be able to say which pull requests this install carries."; }
  for number in $numbers; do
    [[ $number =~ ^[0-9]+$ ]] \
      || refuse "GitHub must be able to say which pull requests this install carries."
    CARRIED="$CARRIED$SLUG#$number"$'\n'
  done
done
CARRIED=$(printf '%s' "$CARRIED" | sort -u)

(cd "$SRC" && npm ci --no-audit --no-fund && npm run build) >"$LOG" 2>&1 \
  || { show_log; refuse "Commit $COMMIT must build before it can be installed."; }

LEDGER=$(fm_quarterdeck_ledger)
# What the build itself would open: its database version, the database path, then
# one `<label>\t<path>` line for each fleet home.
# shellcheck disable=SC2016  # Node, not the shell, expands these.
FACTS=$(cd "$SRC" && node --input-type=module -e '
  const at = (f) => import(process.argv[1] + "/dist/src/" + f);
  const db = await at("work-db.js");
  const questions = await at("work-questions.js");
  const fleet = await at("fleet.js");
  console.log(db.CURRENT_WORK_SCHEMA_VERSION);
  console.log(questions.resolveQuestionsConfig(process.argv[2]).workDbPath);
  for (const h of fleet.resolveFleetHomes(process.argv[2])) console.log((h.estate ?? "main") + "\t" + h.path);
' "$SRC" "$LEDGER" 2>"$LOG") \
  || { show_log; refuse "The database version in commit $COMMIT must be readable."; }
{ IFS= read -r NEW; IFS= read -r DB; HOMES=$(cat); } <<<"$FACTS"
[[ $NEW =~ ^[1-9][0-9]*$ ]] || refuse "The database version in commit $COMMIT must be readable."
case "$DB" in /*) ;; *) refuse "The live work database must be named by an absolute path." ;; esac

db_version() { sqlite3 -readonly "$1" 'PRAGMA user_version;' 2>/dev/null; }

# Print every reason to refuse; return 1 when there is one.
judge() {
  local clear=0 answer task="quarterdeck-db-v$NEW" words="Upgrade the work database to version $NEW"
  local page backlog cards card rc=0
  LIVE=$(db_version "$DB") && [[ $LIVE =~ ^[0-9]+$ ]] \
    || refuse "The live work database's version must be readable."
  if [ "$NEW" -lt "$LIVE" ]; then
    printf 'refused: Choose a newer commit, because this one supports database version %s and the live database is at %s.\n' "$NEW" "$LIVE"
    clear=1
  elif [ "$NEW" -gt "$LIVE" ]; then
    answer=$("$SCRIPT_DIR/fm-captain-hold.sh" answered-with "$task" "$words" 2>&1) || rc=$?
    case "$rc" in
      0) ;;
      1)
        printf 'refused: This install upgrades the shared work database from version %s to %s, so the captain must first answer "%s" on task %s.\n' \
          "$LIVE" "$NEW" "$words" "$task"
        clear=1
        ;;
      *)
        [ -z "$answer" ] || printf '%s\n' "$answer" >&2
        refuse "The captain's recorded answers must be readable before the work database is upgraded."
        ;;
    esac
  fi

  page=$(fm_run_timed 30 "$CLI" list --status open,snoozed --json 2>/dev/null) \
    || refuse "The open questions on the Quarterdeck page must be readable."
  page=$(jq -ce '[.items[] | select(.kind != "info")
      | {card:.key, links:[.links[]? | if type == "object" then .url else . end]}]' <<<"$page" 2>/dev/null) \
    || refuse "The open questions on the Quarterdeck page must be readable."
  backlog=$(fm_run_timed 60 "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null) \
    || refuse "This home's open captain questions must be readable."
  backlog=$(jq -ce 'if .backlog.present then [.backlog.records[]
      | select(.hold_kind == "captain" and .state != "done") | {card:.id, links:(.links // [])}]
      else error("no backlog") end' <<<"$backlog" 2>/dev/null) \
    || refuse "This home's open captain questions must be readable."
  cards=$(printf '%s\n%s\n' "$page" "$backlog" | jq -rs --arg carried "$CARRIED" '
    ($carried | split("\n")) as $carried
    | add[] | .card as $card | .links[]
    | capture("^https?://(www\\.)?github\\.com/(?<repo>[^/]+/[^/]+)/pull/(?<n>[0-9]+)"; "i")
    | select(((.repo | ascii_downcase) + "#" + .n) as $pr | $carried | index($pr))
    | "\($card)\thttps://github.com/\(.repo)/pull/\(.n)"' 2>/dev/null) \
    || refuse "The links on open captain questions must be readable."
  while IFS=$'\t' read -r card answer; do
    [ -n "$card" ] || continue
    printf 'refused: The captain must first settle the open question %s, because this install carries %s.\n' "$card" "$answer"
    clear=1
  done < <(printf '%s\n' "$cards" | sort -u)
  return "$clear"
}

judge || exit 1
if [ "$CHECK" = 1 ]; then
  printf 'clear: commit %s can be installed; the work database goes from version %s to %s.\n' "$COMMIT" "$LIVE" "$NEW"
  exit 0
fi

[ -n "$HOMES" ] || refuse "List the fleet homes in Quarterdeck's config.json so the install can be rehearsed."
TARBALL=$(cd "$SRC" && npm pack --silent 2>"$LOG" | tail -1) && [ -f "$SRC/$TARBALL" ] \
  || { show_log; refuse "Commit $COMMIT must pack before it can be installed."; }

mkdir -p "$DATA/quarterdeck-installs"
BACKUP=$(mktemp -d "$DATA/quarterdeck-installs/$(date -u +%Y%m%dT%H%M%SZ)-${COMMIT:0:12}.XXXXXX") \
  || failed "The backup directory could not be made, so nothing was installed."
{ cp -a -- "$PACKAGE" "$BACKUP/package" \
  && (cd "$BACKUP" && sqlite3 -readonly "$DB" '.backup work.sqlite') \
  && [ "$(sqlite3 -readonly "$BACKUP/work.sqlite" 'PRAGMA quick_check;')" = ok ] \
  && [ "$(db_version "$BACKUP/work.sqlite")" = "$LIVE" ]; } >"$LOG" 2>&1 \
  || { show_log; failed "The backup could not be made and checked, so nothing was installed."; }
printf 'backup: %s\n' "$BACKUP"

COPY="$WORK/copy.sqlite"
cp -- "$BACKUP/work.sqlite" "$COPY" || failed "The rehearsal copy could not be made, so nothing was installed."
# --host marks each home as a copy, so the importer reads it and never edits its
# backlog; without it an import can take holds off in the real home.
while IFS=$'\t' read -r label path; do
  WORK_DB_PATH="$COPY" node "$SRC/dist/src/work-cli.js" import "$path" --home "$label" \
    --host rehearsal --no-ledger --json </dev/null >"$LOG" 2>&1 \
    || { show_log; failed "The rehearsal failed for home $label, so nothing was installed."; }
done <<<"$HOMES"
[ "$(db_version "$COPY")" = "$NEW" ] \
  || failed "The rehearsal did not reach database version $NEW, so nothing was installed."
printf 'rehearsed: every fleet home on a copy of the database\n'

# Building and rehearsing take minutes, and a question can open meanwhile.
judge || exit 1

npm install -g "$SRC/$TARBALL" >"$LOG" 2>&1 \
  || { show_log; failed "npm could not install the package; the previous one is in $BACKUP/package."; }
printf '%s\n' "$COMMIT" > "$RECORD" \
  || failed "The package was installed but its commit could not be recorded in $RECORD."
systemctl --user restart "$UNIT" >"$LOG" 2>&1 \
  || { show_log; failed "Commit $COMMIT was installed but $UNIT did not restart; the backup is $BACKUP."; }
node "$PACKAGE/dist/src/work-cli.js" setup >"$LOG" 2>&1 \
  || { show_log; failed "Commit $COMMIT was installed but its agent skills were not; run work-axi setup."; }

PORT=$(fm_quarterdeck_conf "$CONFIG" port)
[[ $PORT =~ ^[0-9]+$ ]] || PORT=${QUARTERDECK_WEB_PORT:-4380}
for page in / /api/plan /api/prs /api/fleet /api/items; do
  curl -sf -o /dev/null --max-time 30 --retry 10 --retry-delay 2 --retry-all-errors "http://127.0.0.1:$PORT$page" \
    || failed "Commit $COMMIT was installed but $page does not answer; the backup is $BACKUP."
done
printf 'installed: %s\n' "$COMMIT"
