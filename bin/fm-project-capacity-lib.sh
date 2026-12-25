#!/usr/bin/env bash
# fm-project-capacity-lib.sh - how many workers a project admits at once on this
# machine, and whether a fresh worker spawn still fits.
#
# A project can depend on a machine-local resource that only a few workers can
# use at the same time: a heavy test suite, a local editor stack, a device.
# Firstmate cannot see which part of a worker's life touches that resource, so
# the captain declares how many workers the project admits on this machine, and
# bin/fm-spawn.sh defers a fresh worker beyond that number instead of launching
# it only to spend full-context turns retrying the resource. A deferred task
# keeps its queued backlog item and is dispatched again when a place frees.
# Without a declaration nothing changes and dispatch stays uncapped
# (AGENTS.md section 7).
#
# This file is the single owner of the declaration format, of what holds a
# place, and of the admission verdict. docs/configuration.md "Project capacity"
# is the operator reference, and bin/fm-spawn.sh owns where the check runs.
#
# Declaration: config/project-capacity in the local root Firstmate home (the home
# bin/fm-wake-lib.sh's fm_firstmate_root_home resolves), so every home on this
# machine reads the same number for the same machine's resources. One line per
# project:
#   <project-name> <capacity>
# <project-name> is the project's registered name, which is the basename of its
# clone directory, and <capacity> is a positive integer of at most six digits.
# The capacity is the last whitespace-separated field, so the name before it may
# contain spaces. Blank lines are ignored. A line is a comment when it is `#`,
# when `#` is followed by whitespace, or when it starts with `#` and its last
# field is not an integer. A project whose name begins with `#` is declared by
# writing that `#` immediately against the rest of the name and ending the line
# with the capacity, for example `#repo 2`. A name that is `#`, or that begins
# with `#` followed by a space, is the same spelling as a comment and cannot be
# declared. Any other shape, a project named twice, or an unreadable file makes
# the whole declaration unreadable, and bin/fm-spawn.sh then refuses every fresh
# ship or scout spawn from this machine's homes rather than guessing which limit
# was meant.
#
# Worker tool limit: a line whose name is `harness/` and one or more recorded
# harness names joined by `+` limits how many workers run on those tools at once,
# counted together across every project and every local home on this machine:
#   harness/gemini+agy <limit>
# A clone directory's name cannot hold a slash, so such a line never names a
# project. A harness named in two of these lines makes the declaration unreadable,
# and a home with no such line has no such limit. A place in it is held by a
# worker whose agent is live, by the liveness rule under Occupancy below; a
# recorded PR handoff does not free it, because the limit is on live agents and
# not on local resources. It is separate from the project limits: it covers the
# harnesses exempt from those, and a worker on another harness must fit both.
#
# Occupancy: a project's place is held by every task record, in any local
# Firstmate home on this machine (fm_local_firstmate_state_dirs in
# bin/fm-wake-lib.sh), that
#   - is not a secondmate, which is a persistent home rather than a worker,
#   - names the same project identity, meaning its project resolves to the same
#     shared project lock path (fm_treehouse_project_lock_path), which is keyed
#     by the project's resolved origin, so workers in any clone of that origin
#     are counted,
#   - does not run on an exempt harness (FM_PROJECT_CAPACITY_EXEMPT_HARNESSES),
#     read from the task record's harness= line, and
#   - has no recorded PR handoff: the pr= line bin/fm-pr-check.sh records when a
#     worker's PR is ready, after which the worker waits on review or merge and
#     no longer uses local resources, and
#   - has a live session, no endpoint, or an endpoint whose liveness cannot be
#     proven absent. A parked lane, whose endpoint is proven gone or holds only
#     a shell, holds no place unless a firstmate action still holds its record
#     or its control lock (fm_project_capacity_occupants), or it is down for its
#     own relaunch (Relaunch place below).
# A place therefore frees when a PR-based ship records its ready PR, when its
# endpoint is proven gone or holds only a shell, or when any task is cleaned up
# and its record removed. A local-only ship and a scout hold their place while
# their session is live, while they have no endpoint or their liveness cannot be
# proven, while a firstmate action holds their record or control lock, or while
# they keep a relaunch place. A worker that is steered back into work after its
# PR handoff is not counted again.
# The declaration is matched by the spawning clone's directory name, so clones
# of one origin share the cap only when they use that same directory name. A
# clone of that origin under a different directory name finds no declaration
# and is not capped, though its workers still count as holders for a
# same-origin clone that is capped.
# A record whose project directory no longer exists cannot be matched and holds
# no place. Remote homes are never walked, because their workers run on another
# machine.
#
# Exempt harnesses: workers on a separate subscription sit outside the machine
# worker caps by the captain's standing rule, so a lane whose recorded harness is
# gemini or agy neither holds a place nor is refused by this cap. Only the
# recorded harness= counts, never a model or provider name. This exempts nothing
# else: a worker tool limit, lane capacity (bin/fm-capacity.sh) and every other
# cap still apply to them.
#
# A relaunch of a lane that was already parked is admitted like a fresh spawn,
# against the live lanes other than itself. A relaunch of a lane whose agent was
# alive until bin/fm-control.sh stopped it to replace it keeps the place it
# held, so it is not refused after its agent was stopped. The worker tool limit is
# asked by bin/fm-control.sh itself before it stops anything, because a relaunch
# can move a live worker onto a limited tool.
#
# Relaunch place: when that replacement then fails to launch, or the relaunch
# dies after the stop, the lane has no agent and no lock. state/<id>.relaunch-place
# keeps the place the stopped agent held, so a new start is still refused at the
# limit and a relaunch of the same lane is admitted. It is two lines:
#   stopped_at=<epoch seconds>
#   harness=<the stopped agent's recorded harness>
# bin/fm-control.sh relaunch writes it before it stops a live agent and stamps it
# again once the stop is proven. It is valid for FM_RELAUNCH_PLACE_SECS from that
# stamp, and a retry that finds no agent to stop never renews it. It counts only
# while the lane's agent is not positively alive: unknown liveness keeps the
# place, and a live lane is counted by its current recorded harness alone. The
# record's harness decides which places it keeps: a project place unless that
# harness is exempt, and a worker tool place only in that harness's own group.
# bin/fm-control.sh relaunch removes it once it sees the replacement alive. A
# direct bin/fm-spawn.sh --relaunch does not wait, so it removes it only when the
# replacement already reads alive after launch delivery. bin/fm-control.sh exit
# (which idle exit and review park use) and teardown remove it. An expired,
# future-dated or malformed record counts as none, and the lane is then an
# ordinary parked lane.
#
# Race safety: bin/fm-spawn.sh evaluates admission while holding the shared
# project lock and keeps holding it until the new task record is published, so
# two concurrent spawns for one project can never both publish from the same
# count. A spawn on an uncapped project can still publish a holder for a capped
# same-origin clone, so every backend takes that lock whenever the declaration
# caps any project; Orca, which otherwise never takes it, is included. Freeing a
# place needs no lock, because removing a record or adding pr= only ever lowers
# the count.
# A worker tool limit spans projects, so it is evaluated under the machine-wide
# lane-admission lock in the local root home (state/.lane-admission.lock), which
# is also held until the record is published.
#
# Requires bin/fm-wake-lib.sh (root home, local homes, project lock path, lock holder),
# bin/fm-secondmate-registry-lib.sh (which the local-homes walk reads), and
# bin/fm-backend.sh (fm_meta_get, fm_backend_agent_state, fm_backend_on_meta_socket) to be sourced first. No side effects on source.

# Exit status of a spawn deferred because the project is at capacity: the
# sysexits "temporary failure" code, so a caller can tell a deferral that leaves
# the task queued from an ordinary failure.
# shellcheck disable=SC2034 # read by bin/fm-spawn.sh after sourcing.
FM_PROJECT_CAPACITY_DEFER_EXIT=75

# Harnesses outside the project capacity cap (space-separated names).
FM_PROJECT_CAPACITY_EXEMPT_HARNESSES="gemini agy"

# How long a lane stopped by its own relaunch keeps its place.
FM_RELAUNCH_PLACE_SECS=3600

fm_relaunch_place_write() {  # <state-dir> <id> <harness>
  local file="$1/$2.relaunch-place"
  printf 'stopped_at=%s\nharness=%s\n' "$(date +%s)" "$3" > "$file.tmp" && mv -f "$file.tmp" "$file"
}

fm_relaunch_place_clear() {  # <state-dir> <id>
  rm -f "$1/$2.relaunch-place" "$1/$2.relaunch-place.tmp"
}

# Whether <id>'s agent is positively alive at its recorded endpoint.
fm_relaunch_place_agent_alive() {  # <state-dir> <id>
  local meta="$1/$2.meta" state
  state=$(fm_backend_on_meta_socket "$meta" fm_backend_agent_state \
    "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null)
  [ "$state" = alive ]
}

# Whether <id> keeps a relaunch place: in worker tool group <group>, or in its
# project when <group> is empty.
fm_relaunch_place_kept() {  # <state-dir> <id> [group]
  local file="$1/$2.relaunch-place" stopped harness now
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  stopped=$(fm_meta_get "$file" stopped_at)
  harness=$(fm_meta_get "$file" harness)
  case "$stopped" in '' | 0* | *[!0-9]*) return 1 ;; esac
  [ "${#stopped}" -le 12 ] && [ -n "$harness" ] || return 1
  now=$(date +%s)
  [ "$stopped" -le "$now" ] && [ $((now - stopped)) -lt "$FM_RELAUNCH_PLACE_SECS" ] || return 1
  if [ -n "${3:-}" ]; then
    case "+$3+" in *"+$harness+"*) ;; *) return 1 ;; esac
  else
    ! fm_project_capacity_harness_exempt "$harness" || return 1
  fi
  ! fm_relaunch_place_agent_alive "$1" "$2"
}

# Whether <harness> is exempt from the project capacity cap.
fm_project_capacity_harness_exempt() {  # <harness>
  case " $FM_PROJECT_CAPACITY_EXEMPT_HARNESSES " in
    *" $1 "*) [ -n "$1" ] ;;
    *) return 1 ;;
  esac
}

# The config directory holding this machine's declaration: the spawning home's
# own <config-dir> when that home is the local root (so an override of it
# applies), otherwise the root home's config/.
fm_project_capacity_config_dir() {  # <spawning-home> <spawning-config-dir>
  local home=$1 config=$2 root home_real
  root=$(fm_firstmate_root_home "$home") || return 1
  home_real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  if [ "$root" = "$home_real" ]; then
    printf '%s\n' "$config"
  else
    printf '%s/config\n' "$root"
  fi
}

# Read the declared capacity for one project.
# Sets FM_PROJECT_CAPACITY_FILE to the declaration path, FM_PROJECT_CAPACITY
# to the project's capacity, or to empty when the project declares none, and
# FM_PROJECT_CAPACITY_ANY to 1 when the declaration caps any project at all, and
# FM_PROJECT_CAPACITY_DECLARED to the names read. FM_HARNESS_LIMITS gets one
# `<harness>[+<harness>...] <limit>` entry for each worker tool limit.
# Returns 1 with FM_PROJECT_CAPACITY_ERROR when the declaration is unreadable.
fm_project_capacity_lookup() {  # <config-dir> <project-name>
  local name=$2 line lineno=0 pname pcap seen='|' tools='+' group tool
  FM_PROJECT_CAPACITY_FILE="$1/project-capacity"
  FM_PROJECT_CAPACITY=
  FM_PROJECT_CAPACITY_ANY=
  FM_PROJECT_CAPACITY_DECLARED=()
  FM_HARNESS_LIMITS=()
  FM_PROJECT_CAPACITY_ERROR=
  if [ ! -e "$FM_PROJECT_CAPACITY_FILE" ] && [ ! -L "$FM_PROJECT_CAPACITY_FILE" ]; then
    return 0
  fi
  if [ ! -f "$FM_PROJECT_CAPACITY_FILE" ] || [ ! -r "$FM_PROJECT_CAPACITY_FILE" ]; then
    FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    # '#' followed by whitespace is always a comment, including one that ends
    # with a number. A line that begins with '#' glued to the rest of a name is
    # a declaration only when its last field is an integer; any other such line
    # stays a comment, so a note does not refuse every spawn.
    case "$line" in
      '' | '#' | '#'[[:space:]]*) continue ;;
      '#'*)
        case "${line##*[[:space:]]}" in
          *[!0-9]*) continue ;;
        esac
        ;;
    esac
    # The capacity is the last field, so the name before it may hold spaces.
    pcap=${line##*[[:space:]]}
    pname=${line%"$pcap"}
    pname=${pname%"${pname##*[![:space:]]}"}
    if [ -z "$pname" ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno is not '<project-name> <capacity>'"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$pcap" in
      '' | *[!0-9]* | 0*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity that is not a positive integer"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    if [ "${#pcap}" -gt 6 ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity longer than six digits"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$pname" in
      harness/*)
        group=${pname#harness/}
        case "+$group+" in
          *[!a-z0-9+-]* | *++*)
            FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno is not 'harness/<name>[+<name>...] <limit>'"
            FM_PROJECT_CAPACITY=
            return 1
            ;;
        esac
        while IFS= read -r tool; do
          case "$tools" in
            *"+$tool+"*)
              FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno limits $tool a second time"
              FM_PROJECT_CAPACITY=
              return 1
              ;;
          esac
          tools="$tools$tool+"
        done <<< "${group//+/$'\n'}"
        FM_HARNESS_LIMITS+=("$group $pcap")
        continue
        ;;
    esac
    case "$seen" in
      *"|$pname|"*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno names $pname a second time"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    seen="$seen$pname|"
    FM_PROJECT_CAPACITY_DECLARED+=("$pname")
    [ "$pname" != "$name" ] || FM_PROJECT_CAPACITY=$pcap
  done < "$FM_PROJECT_CAPACITY_FILE"
  [ "$seen" = '|' ] || FM_PROJECT_CAPACITY_ANY=1
  return 0
}

# Find the worker tool limit that covers <harness> in the declaration last read.
# Sets FM_HARNESS_LIMIT and FM_HARNESS_LIMIT_GROUP (names joined by `+`), or
# returns 1 when none does.
fm_harness_limit_for() {  # <harness>
  local entry
  FM_HARNESS_LIMIT=
  FM_HARNESS_LIMIT_GROUP=
  [ -n "$1" ] || return 1
  for entry in "${FM_HARNESS_LIMITS[@]+"${FM_HARNESS_LIMITS[@]}"}"; do
    case "+${entry% *}+" in
      *"+$1+"*)
        FM_HARNESS_LIMIT=${entry##* }
        FM_HARNESS_LIMIT_GROUP=${entry% *}
        return 0
        ;;
    esac
  done
  return 1
}

# Whether one more worker fits the limit fm_harness_limit_for found. The caller
# holds the lane-admission lock. A lane that keeps a relaunch place in the group
# already counts there, so it is admitted without a count. Returns 1 with
# FM_HARNESS_LIMIT_REASON when the places are taken, and 2 with
# FM_PROJECT_CAPACITY_ERROR when they cannot be counted.
fm_harness_limit_admits() {  # <first-state> <own-id>
  FM_HARNESS_LIMIT_REASON=
  ! fm_relaunch_place_kept "$1" "$2" "$FM_HARNESS_LIMIT_GROUP" || return 0
  fm_harness_limit_occupants "$FM_HARNESS_LIMIT_GROUP" "$1" "$2" || return 2
  [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_HARNESS_LIMIT" ] || return 0
  # shellcheck disable=SC2034 # Read by the sourcing callers.
  FM_HARNESS_LIMIT_REASON="this machine admits $FM_HARNESS_LIMIT worker(s) at once on ${FM_HARNESS_LIMIT_GROUP//+/ and } together ($FM_PROJECT_CAPACITY_FILE) and $FM_PROJECT_CAPACITY_OCCUPANTS live ones already hold a place ($FM_PROJECT_CAPACITY_OCCUPANT_IDS)"
  return 1
}

# Whether a live process holds <lockdir>: the per-task record lock a spawn holds
# through launch delivery, or the control lock bin/fm-control.sh relaunch holds
# for its whole transaction.
fm_project_capacity_lock_held() {  # <lockdir>
  local pid
  pid=$(cat "$1/pid" 2>/dev/null) || return 1
  fm_lock_holder_alive "$1" "$pid"
}

# Returns 0 when tmux answers with its sessions, or when the server is gone: tmux
# says no server is running, or its socket file is absent. Any other error
# returns 1. See fm_project_capacity_lane_parked for how the verdict is used.
fm_project_capacity_tmux_gone_or_answering() {
  local out
  out=$(LC_ALL=C tmux list-sessions 2>&1) && return 0
  case "$out" in
    *"no server running on "*|*"error connecting to "*" (No such file or directory)") return 0 ;;
  esac
  return 1
}

# Whether the probe proves <target>'s agent gone on a reachable backend. A tmux
# endpoint reads missing also when the tmux server cannot be reached, which
# proves nothing about the window, so missing counts as gone only while that
# server answers, or when tmux says definitively that no server is running or its
# socket file is absent: a server exits when its last session closes, so that is
# the usual parked state and no session exists. Any other server error, such as a
# permission error, still proves nothing and the lane keeps its place. Both reads
# must reach the lane's own server, so call it through fm_backend_on_meta_socket.
fm_project_capacity_lane_parked() {  # <backend> <target>
  case "$(fm_backend_agent_state "$1" "$2" 2>/dev/null)" in
    dead) return 0 ;;
    missing) [ "$1" != tmux ] || fm_project_capacity_tmux_gone_or_answering ;;
    *) return 1 ;;
  esac
}

# Count the task records holding a place in one project's capacity. A matching
# record whose endpoint has no live session is a parked lane and is not counted,
# unless it keeps a relaunch place.
# <project-lock> is fm_treehouse_project_lock_path for the project being
# admitted, and <project-dir> is that project's own directory, which matches
# without recomputing its identity. The local homes come from
# fm_local_firstmate_state_dirs <first-state>. <own-id> is the task being
# admitted; its own record in <first-state> is the one this spawn replaces, so
# it is not counted.
# Sets FM_PROJECT_CAPACITY_OCCUPANTS to the count and
# FM_PROJECT_CAPACITY_OCCUPANT_IDS to a comma-separated list of the holders,
# each outside <first-state> qualified with its home. Returns 1 with
# FM_PROJECT_CAPACITY_ERROR when the local homes cannot be enumerated, or when
# a state directory or task record in them cannot be read, since skipping it
# could undercount the holders.
fm_project_capacity_occupants() {  # <project-lock> <project-dir> <first-state> <own-id>
  fm_capacity_count '' "$@"
}

# The same count for a worker tool limit: every live worker of any project whose
# recorded harness is in <group>.
fm_harness_limit_occupants() {  # <group> <first-state> <own-id>
  fm_capacity_count "$1" '' '' "$2" "$3"
}

fm_capacity_count() {  # <group-or-empty> <project-lock> <project-dir> <first-state> <own-id>
  local group=$1 want=$2 own=$3 first=$4 self=$5 harness state meta kind project lock id label i
  local backend target uses kept
  local -a cache_dirs cache_locks
  FM_PROJECT_CAPACITY_OCCUPANTS=0
  FM_PROJECT_CAPACITY_OCCUPANT_IDS=
  FM_PROJECT_CAPACITY_ERROR=
  fm_local_firstmate_state_dirs "$first" || {
    FM_PROJECT_CAPACITY_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
    return 1
  }
  cache_dirs=("$own")
  cache_locks=("$want")
  for state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    if [ -e "$state" ] && { [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; }; then
      FM_PROJECT_CAPACITY_ERROR="local Firstmate state directory $state cannot be read"
      return 1
    fi
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      [ "$meta" != "$first/$self.meta" ] || continue
      [ -r "$meta" ] || {
        FM_PROJECT_CAPACITY_ERROR="task record $meta cannot be read"
        return 1
      }
      kind=$(fm_meta_get "$meta" kind)
      [ "$kind" != secondmate ] || continue
      harness=$(fm_meta_get "$meta" harness)
      id=$(basename "$meta" .meta)
      # A failed relaunch can leave a record that names the replacement's harness,
      # so a kept place is matched by the stopped agent's harness instead.
      uses=1 kept=0
      ! fm_relaunch_place_kept "$state" "$id" "$group" || kept=1
      if [ -n "$group" ]; then
        case "+$group+" in *"+${harness:-/}+"*) ;; *) uses=0 ;; esac
      else
        [ -z "$(fm_meta_get "$meta" pr)" ] || continue
        ! fm_project_capacity_harness_exempt "$harness" || uses=0
      fi
      [ "$uses" -eq 1 ] || [ "$kept" -eq 1 ] || continue
      if [ -z "$group" ]; then
        project=$(fm_meta_get "$meta" project)
        [ -n "$project" ] || continue
        lock=
        i=0
        while [ "$i" -lt "${#cache_dirs[@]}" ]; do
          if [ "${cache_dirs[$i]}" = "$project" ]; then
            lock=${cache_locks[$i]}
            break
          fi
          i=$((i + 1))
        done
        if [ "$i" -ge "${#cache_dirs[@]}" ]; then
          lock=$(fm_treehouse_project_lock_path "$project" 2>/dev/null) || lock=
          cache_dirs+=("$project")
          cache_locks+=("$lock")
        fi
        [ -n "$lock" ] && [ "$lock" = "$want" ] || continue
      fi
      # Only a live session loads the machine. A record with no endpoint, or one
      # whose liveness is unknown, still holds its place.
      backend=$(fm_backend_of_meta "$meta")
      target=$(fm_backend_target_of_meta "$meta")
      # A lane whose record a spawn or lifecycle action has locked may be
      # waiting for its launch to reach the endpoint, and a lane being replaced
      # by bin/fm-control.sh relaunch reads dead between its stop and its new
      # agent while that transaction holds the lane's control lock; both keep
      # their place.
      if [ -n "$target" ] &&
        ! fm_project_capacity_lock_held "$state/.control-$id.lock" &&
        ! fm_project_capacity_lock_held "$(fm_meta_lock_path "$meta")" &&
        fm_backend_on_meta_socket "$meta" fm_project_capacity_lane_parked "$backend" "$target"; then
        [ "$kept" -eq 1 ] || continue
      fi
      label=$id
      [ "$state" = "$first" ] || label="$id in $(dirname "$state")"
      FM_PROJECT_CAPACITY_OCCUPANTS=$((FM_PROJECT_CAPACITY_OCCUPANTS + 1))
      FM_PROJECT_CAPACITY_OCCUPANT_IDS="${FM_PROJECT_CAPACITY_OCCUPANT_IDS:+$FM_PROJECT_CAPACITY_OCCUPANT_IDS, }$label"
    done
  done
  return 0
}

# One line per declared project and worker tool limit: its cap and who holds a
# place now, for a supervisor that is about to start work. The spawn itself counts
# again.
fm_project_capacity_report() {  # <home> <config-dir> <state-dir> <projects-dir>
  local config name lock limit held
  local -a names
  if ! config=$(fm_project_capacity_config_dir "$1" "$2") || ! fm_project_capacity_lookup "$config" ''; then
    printf 'The declared project limits cannot be read, so every start is refused: %s\n' "${FM_PROJECT_CAPACITY_ERROR:-no root home}"
    return 0
  fi
  names=("${FM_PROJECT_CAPACITY_DECLARED[@]+"${FM_PROJECT_CAPACITY_DECLARED[@]}"}")
  for name in "${names[@]+"${names[@]}"}"; do
    fm_project_capacity_lookup "$config" "$name" || continue
    if [ -d "$4/$name" ] && lock=$(fm_treehouse_project_lock_path "$4/$name" 2>/dev/null) \
      && fm_project_capacity_occupants "$lock" "$4/$name" "$3" ''; then
      printf '%s: %s of %s places held%s\n' "$name" "$FM_PROJECT_CAPACITY_OCCUPANTS" "$FM_PROJECT_CAPACITY" "${FM_PROJECT_CAPACITY_OCCUPANT_IDS:+ ($FM_PROJECT_CAPACITY_OCCUPANT_IDS)}"
    else
      printf '%s: at most %s at once; who holds a place could not be counted\n' "$name" "$FM_PROJECT_CAPACITY"
    fi
  done
  [ "${#names[@]}" -eq 0 ] || printf 'Workers on %s hold no place in a project limit.\n' "${FM_PROJECT_CAPACITY_EXEMPT_HARNESSES// / or }"
  for name in "${FM_HARNESS_LIMITS[@]+"${FM_HARNESS_LIMITS[@]}"}"; do
    limit=${name##* } name=${name% *}
    if fm_harness_limit_occupants "$name" "$3" ''; then
      held=${FM_PROJECT_CAPACITY_OCCUPANT_IDS:+ ($FM_PROJECT_CAPACITY_OCCUPANT_IDS)}
      printf 'Workers on %s, all projects and homes together: %s of %s places held%s\n' "${name//+/ or }" "$FM_PROJECT_CAPACITY_OCCUPANTS" "$limit" "$held"
    else
      printf 'Workers on %s, all projects and homes together: at most %s at once; who holds a place could not be counted\n' "${name//+/ or }" "$limit"
    fi
  done
}
