# shellcheck shell=bash
# Shared tasks-axi backend selection and compatibility probe for bootstrap,
# teardown, and secondmate backlog handoff.
# Usage: . bin/fm-tasks-axi-lib.sh
#
# Compatible means tasks-axi --version reports FM_TASKS_AXI_MIN or newer,
# `tasks-axi update --help` exposes --archive-body for recoverable note rewrites,
# and `tasks-axi mv --help` exposes [<id>...] for atomic multi-ID moves required
# by secondmate handoffs.
# FM_TASKS_AXI_MIN follows the axi-family floor policy owned beside the floor
# constants in bin/fm-bootstrap.sh.
# The feature probes are a separate concern and stay as defense in depth for
# stripped or forked builds that advertise a current version without those flags.
# `config/backlog-backend=manual` opts out of tasks-axi for routine firstmate
# backlog mutations, but validated secondmate handoffs always use `tasks-axi mv`.
# Absent or any other value keeps the default tasks-axi backend path, falling
# back to manual mutation when the tool is not compatible.
# fm_tasks_axi_backend_resolve owns backend precedence: TASKS_AXI_BACKEND when
# set, then a backend in the working root's .tasks.toml, then one in
# $HOME/.tasks-axi/config.toml, then markdown. Lower-priority sources are read
# only when no earlier source supplies a backend; absent files keep that fallback.
# A detected unreadable or nonregular configuration file, including a dangling
# symlink, returns 2 with a path diagnostic on stderr and no backend on stdout.
# fm_tasks_axi_backend delegates to that resolver and preserves its status;
# callers must check it before selecting backend-specific flags or exemptions.
#
# This file is the single owner of FM_TASKS_AXI_MIN. bin/fm-bootstrap.sh turns a
# failing check into the operator-facing OUTDATED diagnostic, whose requirement
# text renders the check reason below.
#
# COMPATIBILITY VERDICT REUSE. fm_tasks_axi_compatible costs three tasks-axi
# subprocesses, and one session start needs the same verdict twice: once in
# bin/fm-session-start.sh's backlog listing and once in the bin/fm-bootstrap.sh
# child it runs. Two reuse layers collapse that to a single probe:
#   - Within a process the first probe's answer is memoised, together with the
#     reason it reached.
#   - Across ONE process hop, a parent that already holds the verdict passes it
#     in FM_TASKS_AXI_COMPATIBLE=0|1 and its reason in FM_TASKS_AXI_CHECK_REASON.
#     Sourcing this file CONSUMES both variables (they are unset from the
#     environment and kept only as private shell variables), so they reach the
#     child that needs them and never leak onward into a spawned agent's
#     environment, where they could outlive a tasks-axi upgrade. Any verdict
#     other than exactly 0 or 1, and any reason outside the vocabulary below, is
#     ignored and the probe runs normally.
#
# CHECK REASON. A verdict alone cannot render the OUTDATED requirement text: a
# build below the floor is answered by the version, while a build at or above it
# is answered by the capability probe it fails. fm_tasks_axi_compatible_probe
# records the reason while it runs those probes, so fm_tasks_axi_missing_capabilities
# reuses its results instead of paying for the same `--help` probes a second
# time - in the same process or across the hop above. Both capability probes
# always run, so the reason names every one the build lacks rather than the first
# a short-circuit reached. The vocabulary is closed: compatible, version,
# update-archive-body, mv-multi-id, and update-archive-body,mv-multi-id.
#
# Both layers are bounded by process lifetime, so a tasks-axi install or upgrade
# is picked up by the next process rather than being cached to disk.

FM_TASKS_AXI_MIN=0.2.6

FM_TASKS_AXI_COMPATIBLE_MEMO=${FM_TASKS_AXI_COMPATIBLE:-}
unset FM_TASKS_AXI_COMPATIBLE
case "$FM_TASKS_AXI_COMPATIBLE_MEMO" in
  0|1) ;;
  *) FM_TASKS_AXI_COMPATIBLE_MEMO= ;;
esac

FM_TASKS_AXI_CHECK_REASON_MEMO=${FM_TASKS_AXI_CHECK_REASON:-}
unset FM_TASKS_AXI_CHECK_REASON
case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
  compatible|version|update-archive-body|mv-multi-id|update-archive-body,mv-multi-id) ;;
  *) FM_TASKS_AXI_CHECK_REASON_MEMO= ;;
esac

fm_tasks_axi_version_parts() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi --version 2>/dev/null) || return 1
  printf '%s\n' "$output" |
    sed -n 's/.*\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p' |
    head -1
}

fm_tasks_axi_compatible() {
  case "$FM_TASKS_AXI_COMPATIBLE_MEMO" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  if fm_tasks_axi_compatible_probe; then
    FM_TASKS_AXI_COMPATIBLE_MEMO=1
    return 0
  fi
  FM_TASKS_AXI_COMPATIBLE_MEMO=0
  return 1
}

fm_tasks_axi_compatible_probe() {
  local parts major minor patch extra
  local min_major min_minor min_patch min_extra
  local missing
  # Every failing path leaves the version reason behind, so a caller rendering
  # the requirement text never derives it a second time; the passing path below
  # replaces it with the capability result.
  FM_TASKS_AXI_CHECK_REASON_MEMO=version
  parts=$(fm_tasks_axi_version_parts) || return 1
  [ -n "$parts" ] || return 1
  IFS=' ' read -r major minor patch extra <<< "$parts"
  # An unparseable version is incompatible, never assumed current, so a
  # development or vendored build cannot pass a floor it was never checked against.
  [ -n "$major" ] && [ -n "$minor" ] && [ -n "$patch" ] && [ -z "$extra" ] || return 1
  IFS='.' read -r min_major min_minor min_patch min_extra <<< "$FM_TASKS_AXI_MIN"
  [ -n "$min_major" ] && [ -n "$min_minor" ] && [ -n "$min_patch" ] && [ -z "$min_extra" ] || return 1
  if [ "$major" -gt "$min_major" ] ||
    { [ "$major" -eq "$min_major" ] && [ "$minor" -gt "$min_minor" ]; } ||
    { [ "$major" -eq "$min_major" ] && [ "$minor" -eq "$min_minor" ] && [ "$patch" -ge "$min_patch" ]; }; then
    # Both probes run before either result decides the verdict, so the reason
    # names every missing capability rather than the first one reached.
    missing=
    fm_tasks_axi_update_has_archive_body || missing=update-archive-body
    fm_tasks_axi_mv_has_multi_id || missing="${missing:+$missing,}mv-multi-id"
    if [ -n "$missing" ]; then
      FM_TASKS_AXI_CHECK_REASON_MEMO=$missing
      return 1
    fi
    FM_TASKS_AXI_CHECK_REASON_MEMO=compatible
    return 0
  fi
  return 1
}

fm_tasks_axi_update_has_archive_body() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi update --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '--archive-body' >/dev/null
}

fm_tasks_axi_mv_has_multi_id() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi mv --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '[<id>...]' >/dev/null
}

# The reason the compatibility probe reached its verdict: "compatible", "version"
# for an absent, unparseable, or below-floor build, or the capability probes the
# build fails. It reuses the probe's own results and runs the probe only when
# nothing has determined them yet, which is the case when a one-hop verdict
# arrives without its reason.
# The result is printed and left in the memo, so a caller inside a command
# substitution still reuses it within that subshell.
fm_tasks_axi_check_reason() {
  [ -n "$FM_TASKS_AXI_CHECK_REASON_MEMO" ] || fm_tasks_axi_compatible_probe >/dev/null 2>&1 || true
  printf '%s' "$FM_TASKS_AXI_CHECK_REASON_MEMO"
}

# The capabilities this build lacks, rendered with the labels the operator-facing
# requirement text uses and joined by " and ". Empty when the version explains
# the verdict by itself or every capability probe passed.
fm_tasks_axi_missing_capabilities() {
  local missing=
  fm_tasks_axi_check_reason >/dev/null
  case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
    *update-archive-body*) missing='update --archive-body' ;;
  esac
  case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
    *mv-multi-id*) missing="${missing:+$missing and }mv multi-ID" ;;
  esac
  printf '%s' "$missing"
}

fm_tasks_axi_backend_from_toml() {  # <toml-path>
  local toml=$1
  [ -f "$toml" ] || return 1
  LC_ALL=C awk '
    function trim(value) {
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      return value
    }
    BEGIN { root=1; found=0; single=sprintf("%c", 39) }
    {
      line=$0
      sub(/[[:space:]]*#.*/, "", line)
      line=trim(line)
      if (line ~ /^\[[^]]+\]$/) {
        root=0
        next
      }
      if (root && line ~ /^backend[[:space:]]*=/) {
        sub(/^backend[[:space:]]*=[[:space:]]*/, "", line)
        line=trim(line)
        if ((substr(line, 1, 1) == "\"" && substr(line, length(line), 1) == "\"") ||
            (substr(line, 1, 1) == single && substr(line, length(line), 1) == single)) {
          print substr(line, 2, length(line) - 2)
          found=1
          exit
        }
      }
    }
    END { if (!found) exit 1 }
  ' "$toml"
}

# Resolve the active tasks-axi backend with the same precedence as tasks-axi.
fm_tasks_axi_backend_resolve() {  # <tasks-axi-working-directory>
  local root=$1 backend
  if [ "${TASKS_AXI_BACKEND+x}" = x ]; then
    printf '%s\n' "$TASKS_AXI_BACKEND"
    return 0
  fi
  local config="$root/.tasks.toml"
  if { [ -d "${config%/*}" ] && [ ! -x "${config%/*}" ]; } ||
    { { [ -e "$config" ] || [ -L "$config" ]; } && { [ ! -f "$config" ] || [ ! -r "$config" ]; }; }; then
    printf 'tasks-axi backend configuration cannot be read at %s\n' "$config" >&2
    return 2
  fi
  if backend=$(fm_tasks_axi_backend_from_toml "$config"); then
    printf '%s\n' "$backend"
    return 0
  fi
  if [ -n "${HOME:-}" ]; then
    config="$HOME/.tasks-axi/config.toml"
    if { [ -d "${config%/*}" ] && [ ! -x "${config%/*}" ]; } ||
      { { [ -e "$config" ] || [ -L "$config" ]; } && { [ ! -f "$config" ] || [ ! -r "$config" ]; }; }; then
      printf 'tasks-axi backend configuration cannot be read at %s\n' "$config" >&2
      return 2
    fi
    if backend=$(fm_tasks_axi_backend_from_toml "$config"); then
      printf '%s\n' "$backend"
      return 0
    fi
  fi
  printf '%s\n' markdown
}

fm_tasks_axi_backend() {  # <tasks-axi-working-directory>
  fm_tasks_axi_backend_resolve "$1"
}

fm_backlog_backend_value() {
  local config_dir=$1 backend_file value
  backend_file="$config_dir/backlog-backend"
  if [ -f "$backend_file" ]; then
    value=$(tr -d '[:space:]' < "$backend_file" 2>/dev/null || true)
    [ -n "$value" ] || value=tasks-axi
    printf '%s\n' "$value"
    return 0
  fi
  printf '%s\n' tasks-axi
}

fm_backlog_backend_manual() {
  local config_dir=$1
  [ "$(fm_backlog_backend_value "$config_dir")" = manual ]
}

fm_tasks_axi_backend_available() {
  local config_dir=$1
  fm_backlog_backend_manual "$config_dir" && return 1
  fm_tasks_axi_compatible
}

# READY ORDER. Firstmate dispatches ready work in explicit queue order first
# (data/queue-order, owned by bin/fm-queue-order-lib.sh), then highest backlog
# priority first (0 through 4, with no priority counted as 2/normal), keeping
# backlog order within one priority. This is the single owner of that order.
# `tasks-axi ready` lists rows in backlog order with no priority column, so
# fm_tasks_axi_ready_by_priority takes its rendered output, the output of
# `tasks-axi list --state queued --fields priority` (priority is then each
# row's last field), and an optional newline-separated list of explicit queue
# order ids. Rows under `ready[N]{...}` are ordered by explicit queue order
# first, then priority 0..4, then backlog order; rows under `held[N]{...}` (for
# `ready --include-held`) are ordered by explicit queue order first, then
# backlog order. Every other line passes through untouched, ids in the explicit
# order that are absent from the listing drop out silently, and a ready row the
# priority listing does not name keeps priority 2. Inputs reach awk through
# ENVIRON, which every supported awk reads intact (a multi-line `-v` value is
# refused by stock macOS awk), and when the reorder fails the output is printed
# exactly as tasks-axi rendered it.
fm_tasks_axi_ready_by_priority() {  # <ready-output> <priority-list-output> [<queue-order-lines>]
  local sorted queue_order=${3-}
  if sorted=$(FM_READY_PRIORITIES=$2 FM_READY_QUEUE_ORDER=$queue_order awk '
    function flush(   ord, p, i) {
      for (ord = 1; ord <= qcount; ord++)
        for (i = 1; i <= n; i++)
          if (qpos[i] == ord) print row[i]
      for (p = 0; p <= 4; p++)
        for (i = 1; i <= n; i++)
          if (qpos[i] == 0 && rank[i] == p) print row[i]
      n = 0
    }
    BEGIN {
      qcount = 0
      qlines = split(ENVIRON["FM_READY_QUEUE_ORDER"], ql, "\n")
      for (i = 1; i <= qlines; i++) {
        line = ql[i]
        sub(/\r$/, "", line)
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") continue
        if (!(line in qrank)) {
          qcount++
          qrank[line] = qcount
        }
      }
      lines = split(ENVIRON["FM_READY_PRIORITIES"], pl, "\n")
      for (i = 1; i <= lines; i++) {
        if (pl[i] ~ /^tasks\[/) { inrows = 1; continue }
        if (!inrows) continue
        if (pl[i] !~ /^[[:space:]]/) { inrows = 0; continue }
        line = pl[i]; sub(/^[[:space:]]+/, "", line)
        id = line; sub(/,.*/, "", id)
        p = line; sub(/.*,/, "", p); gsub(/"/, "", p)
        if (p ~ /^[0-4]$/) prio[id] = p + 0
      }
    }
    /^ready\[/ { if (n) flush(); rows = 1; use_prio = 1; print; next }
    /^held\[/ { if (n) flush(); rows = 1; use_prio = 0; print; next }
    rows && /^[[:space:]]/ {
      id = $0; sub(/^[[:space:]]+/, "", id); sub(/,.*/, "", id)
      n++; row[n] = $0
      qpos[n] = (id in qrank) ? qrank[id] : 0
      rank[n] = (use_prio && (id in prio)) ? prio[id] : 2
      next
    }
    { if (n) flush(); rows = 0; print }
    END { if (n) flush() }
  ' <<<"$1"); then
    printf '%s\n' "$sorted"
  else
    printf '%s\n' "$1"
  fi
}

# Print the task ids listed under `ready[N]{...}` in a `tasks-axi ready` output,
# one per line. Ignores `held[...]` and `ready_public_followups[...]`.
fm_tasks_axi_ready_ids() {  # <ready-output>
  awk '
    /^ready\[[0-9]+\]/ { rows = 1; next }
    rows && /^[[:space:]]/ {
      id = $0
      sub(/^[[:space:]]+/, "", id)
      sub(/,.*/, "", id)
      if (id != "") print id
      next
    }
    { rows = 0 }
  ' <<<"$1"
}

# Remove newline-separated <drop-ids> from the `ready[N]{...}` section of a
# `tasks-axi ready` output, updating `count:` and `ready[N]` (or writing
# `ready: 0 unblocked queued tasks` when none remain) while keeping `held[...]`,
# `ready_public_followups`, and `help[...]` intact. Falls back to the input
# unchanged if awk fails.
fm_tasks_axi_ready_drop_ids() {  # <ready-output> <drop-ids>
  local filtered
  [ -n "${2:-}" ] || { printf '%s\n' "$1"; return 0; }
  if filtered=$(FM_READY_DROP_IDS=$2 awk '
    BEGIN {
      nd = split(ENVIRON["FM_READY_DROP_IDS"], d, "\n")
      for (i = 1; i <= nd; i++) {
        if (d[i] != "") drop[d[i]] = 1
      }
    }
    { lines[++total] = $0 }
    END {
      in_ready = 0
      kept = 0
      ready_hdr = 0
      for (i = 1; i <= total; i++) {
        line = lines[i]
        if (line ~ /^ready\[[0-9]+\]/) {
          in_ready = 1
          ready_hdr = i
          keep[i] = 1
          continue
        }
        if (in_ready && line ~ /^[[:space:]]/) {
          id = line
          sub(/^[[:space:]]+/, "", id)
          sub(/,.*/, "", id)
          if (id in drop) {
            keep[i] = 0
          } else {
            keep[i] = 1
            kept++
          }
          continue
        }
        in_ready = 0
        keep[i] = 1
      }
      for (i = 1; i <= total; i++) {
        if (!keep[i]) continue
        line = lines[i]
        if (ready_hdr > 0 && line ~ /^count:[[:space:]]*[0-9]+[[:space:]]*$/) {
          printf "count: %d\n", kept
          continue
        }
        if (i == ready_hdr) {
          if (kept == 0) {
            print "ready: 0 unblocked queued tasks"
          } else {
            sub(/^ready\[[0-9]+\]/, "ready[" kept "]", line)
            print line
          }
          continue
        }
        print line
      }
    }
  ' <<<"$1"); then
    printf '%s\n' "$filtered"
  else
    printf '%s\n' "$1"
  fi
}

# Reorder rows under `tasks[N]{...}` in a `tasks-axi list` output (such as the
# session-start held group) by explicit queue order first, keeping unlisted
# rows in their existing order after the listed ones.
fm_tasks_axi_order_task_list() {  # <list-output> <queue-order-lines>
  local sorted queue_order=${2-}
  if [ -z "$queue_order" ]; then
    printf '%s\n' "$1"
    return 0
  fi
  if sorted=$(FM_READY_QUEUE_ORDER=$queue_order awk '
    function flush(   ord, i) {
      for (ord = 1; ord <= qcount; ord++)
        for (i = 1; i <= n; i++)
          if (qpos[i] == ord) print row[i]
      for (i = 1; i <= n; i++)
        if (qpos[i] == 0) print row[i]
      n = 0
    }
    BEGIN {
      qcount = 0
      qlines = split(ENVIRON["FM_READY_QUEUE_ORDER"], ql, "\n")
      for (i = 1; i <= qlines; i++) {
        line = ql[i]
        sub(/\r$/, "", line)
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") continue
        if (!(line in qrank)) {
          qcount++
          qrank[line] = qcount
        }
      }
    }
    /^tasks\[/ { if (n) flush(); rows = 1; print; next }
    rows && /^[[:space:]]/ {
      id = $0; sub(/^[[:space:]]+/, "", id); sub(/,.*/, "", id)
      n++; row[n] = $0
      qpos[n] = (id in qrank) ? qrank[id] : 0
      next
    }
    { if (n) flush(); rows = 0; print }
    END { if (n) flush() }
  ' <<<"$1"); then
    printf '%s\n' "$sorted"
  else
    printf '%s\n' "$1"
  fi
}

# Shared refusal text when a shortcut (fm-tasks-axi.sh, fm-send.sh --resolve-key,
# or fm-backlog-handoff.sh) targets a task whose captain hold/card is open.
# One owner keeps every blocked path stating the same rule and exact commands.
fm_captain_hold_open_refusal() {  # <task-id> [<release-flag>]
  local id=$1 release=${2:-}
  printf 'task %s has an open captain hold or card; a captain question closes only by the captain'\''s answer or a recorded reconcile, nothing was changed.\n' "$id"
  printf '  no longer held for the captain (card still up): first bin/fm-captain-hold.sh hold %s --reason "<question>" --needs action --no-follow-ups (or --goes-ahead "<job>" for each job that goes ahead, or --needs decision --option "<A>" --option "<B>" --recommend "<A>"; add --new-question if it already records a resolution; reopen it first if closed)\n' "$id"
  printf '  task closed while held: bin/fm-captain-hold.sh answer %s --decision-file <path> --source "<where>"\n' "$id"
  printf '  open hold, captain answered: bin/fm-captain-hold.sh answer %s --decision-file <path> --source "<where>"%s\n' \
    "$id" "${release:+ --release}"
  printf '  open hold, question no longer needed: bin/fm-captain-hold.sh reconcile close %s --evidence-file <path> --by <supervisor>\n' "$id"
  printf '  open hold, replace question: bin/fm-captain-hold.sh hold %s --reason "<new question>"\n' "$id"
}
