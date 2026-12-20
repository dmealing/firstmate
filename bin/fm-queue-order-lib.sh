# shellcheck shell=bash
# Shared owner of per-home explicit queue order (data/queue-order):
# reading, active-backlog filtering, validation, locking, atomic writes, and
# Do-it-now / Next placement.
# Usage: . bin/fm-queue-order-lib.sh
#
# File format: plain text at <data>/queue-order, one task id per line.
# On read, blank lines and `#` comments are ignored and duplicate ids keep
# their first occurrence. Ids that are no longer queued or held in this home's
# backlog (closed, running unheld in flight, or vanished) drop out silently.
# On write, every id must be a syntactically safe, unique task id that is
# currently queued or held in this home's backlog; unknown, closed (done),
# unheld in-flight, duplicate, and unsafe ids are refused with a clear message.
# docs/configuration.md ("Queue order (data/queue-order)") owns the contract.

FM_QUEUE_ORDER_LOCK_DIR=

fm_queue_order_path() {  # <data-dir>
  printf '%s/queue-order\n' "$1"
}

fm_queue_order_id_safe() {  # <id>
  local id=${1-}
  local LC_ALL=C
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

# Read raw deduplicated task ids from <data-dir>/queue-order, one per line.
# Absent file succeeds with empty stdout. A symlink, non-regular file, or
# unreadable file fails with exit 2 and a diagnostic on stderr.
fm_queue_order_read_raw() {  # <data-dir>
  local path
  path=$(fm_queue_order_path "$1")
  if [ -L "$path" ]; then
    printf 'data/queue-order is a symlink and cannot be read safely\n' >&2
    return 2
  fi
  if [ ! -e "$path" ]; then
    return 0
  fi
  if [ ! -f "$path" ] || [ ! -r "$path" ]; then
    printf 'data/queue-order cannot be read or is not a regular file\n' >&2
    return 2
  fi
  LC_ALL=C awk '
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      if (!(line in seen)) {
        seen[line] = 1
        print line
      }
    }
  ' "$path"
}

# Classify structured tasks in this home's backlog as `<id>\t<status>\t<prio>`
# where <status> is one of queued, held, in_flight, done and <prio> is 0..4
# (default 2). Uses the markdown file directly for the markdown backend (fast,
# read-only, no tasks-axi dependency) and delegates to fm-tasks-axi.sh for
# non-markdown adapters such as Beads. Exit 2 on unreadable backlog/config.
fm_queue_order_backlog_classify() {  # <home-dir> <data-dir> <config-dir>
  local home_dir=$1 data_dir=$2 config_dir=$3 backend=markdown root backlog today
  local lib_dir q_out h_out i_out d_out
  lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  root=$(cd "$data_dir/.." 2>/dev/null && pwd) || root=$home_dir
  if [ "$(type -t fm_tasks_axi_backend_resolve)" = function ]; then
    backend=$(fm_tasks_axi_backend_resolve "$root") || return 2
  elif [ "${TASKS_AXI_BACKEND+x}" = x ]; then
    backend=$TASKS_AXI_BACKEND
  elif [ -f "$root/.tasks.toml" ]; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
    . "$lib_dir/fm-tasks-axi-lib.sh"
    backend=$(fm_tasks_axi_backend_resolve "$root") || return 2
  fi
  if [ "$backend" = markdown ] || [ -z "$backend" ]; then
    backlog="$data_dir/backlog.md"
    if [ ! -e "$backlog" ] && [ ! -L "$backlog" ]; then
      return 0
    fi
    if [ ! -f "$backlog" ] || [ ! -r "$backlog" ]; then
      printf 'backlog cannot be read at %s\n' "$backlog" >&2
      return 2
    fi
    today=$(date -u +%Y-%m-%d)
    LC_ALL=C FM_QO_TODAY="$today" awk '
      function rank_status(st) {
        if (st == "held") return 4
        if (st == "queued") return 3
        if (st == "in_flight") return 2
        if (st == "done") return 1
        return 0
      }
      function extract_meta(rest, key,   s, idx, val) {
        s = rest
        # Match "(key: val" or ", key: val"
        while (match(s, /[(,][ \t]*[A-Za-z0-9_-]+:[ \t]*[^,)]*/)) {
          val = substr(s, RSTART, RLENGTH)
          sub(/^[(,][ \t]*/, "", val)
          idx = index(val, ":")
          if (substr(val, 1, idx - 1) == key) {
            val = substr(val, idx + 1)
            sub(/^[ \t]+/, "", val)
            sub(/[ \t]+$/, "", val)
            return val
          }
          s = substr(s, RSTART + RLENGTH)
        }
        return ""
      }
      function has_hold(rest) {
        return (rest ~ /[(,][ \t]*hold:[ \t]*/)
      }
      BEGIN {
        today = ENVIRON["FM_QO_TODAY"]
        section = ""
        count = 0
      }
      /^##[ \t]+/ {
        h = $0
        sub(/^##[ \t]+/, "", h)
        sub(/[ \t\r]+$/, "", h)
        if (h == "In flight") section = "in_flight"
        else if (h == "Queued") section = "queued"
        else if (h == "Done") section = "done"
        else section = ""
        next
      }
      section == "" { next }
      {
        line = $0
        sub(/\r$/, "", line)
        id = ""
        rest = ""
        if (line ~ /^[-*][ \t]+\[[ xX]\][ \t]+[^ \t]+[ \t]+-[ \t]+/) {
          s = line
          sub(/^[-*][ \t]+\[[ xX]\][ \t]+/, "", s)
          id = s
          sub(/[ \t]+-[ \t]+.*$/, "", id)
          rest = s
          sub(/^[^ \t]+[ \t]+-[ \t]+/, "", rest)
        } else if (line ~ /^[-*][ \t]+\*\*[^*]+\*\*[ \t]+-[ \t]+/) {
          s = line
          sub(/^[-*][ \t]+\*\*/, "", s)
          id = s
          sub(/\*\*[ \t]+-[ \t]+.*$/, "", id)
          rest = s
          sub(/^[^*]+\*\*[ \t]+-[ \t]+/, "", rest)
        } else {
          next
        }
        if (id == "") next
        st = section
        if (section != "done" && has_hold(rest)) {
          hk = extract_meta(rest, "hold-kind")
          hu = extract_meta(rest, "hold-until")
          if (hk == "captain" || hu == "" || hu > today) {
            st = "held"
          }
        }
        p = extract_meta(rest, "priority")
        if (p !~ /^[0-4]$/) p = "2"
        if (!(id in status) || rank_status(st) > rank_status(status[id])) {
          if (!(id in status)) {
            count++
            order[count] = id
          }
          status[id] = st
          prio[id] = p
        }
      }
      END {
        for (i = 1; i <= count; i++) {
          id = order[i]
          printf "%s\t%s\t%s\n", id, status[id], prio[id]
        }
      }
    ' "$backlog"
    return $?
  fi

  # Non-markdown backend (e.g. Beads): query through fm-tasks-axi.sh.
  q_out=$(FM_HOME="$home_dir" FM_DATA_OVERRIDE="$data_dir" FM_CONFIG_OVERRIDE="$config_dir" \
    "$lib_dir/fm-tasks-axi.sh" list --state queued --fields priority 2>/dev/null) || {
      printf 'could not read queued tasks from backlog backend %s\n' "$backend" >&2
      return 2
    }
  h_out=$(FM_HOME="$home_dir" FM_DATA_OVERRIDE="$data_dir" FM_CONFIG_OVERRIDE="$config_dir" \
    "$lib_dir/fm-tasks-axi.sh" list --state held --fields priority 2>/dev/null) || {
      printf 'could not read held tasks from backlog backend %s\n' "$backend" >&2
      return 2
    }
  i_out=$(FM_HOME="$home_dir" FM_DATA_OVERRIDE="$data_dir" FM_CONFIG_OVERRIDE="$config_dir" \
    "$lib_dir/fm-tasks-axi.sh" list --state in_flight --fields priority 2>/dev/null) || {
      printf 'could not read in-flight tasks from backlog backend %s\n' "$backend" >&2
      return 2
    }
  d_out=$(FM_HOME="$home_dir" FM_DATA_OVERRIDE="$data_dir" FM_CONFIG_OVERRIDE="$config_dir" \
    "$lib_dir/fm-tasks-axi.sh" list --state 'done' --fields priority 2>/dev/null) || {
      printf 'could not read done tasks from backlog backend %s\n' "$backend" >&2
      return 2
    }
  FM_QO_Q="$q_out" FM_QO_H="$h_out" FM_QO_I="$i_out" FM_QO_D="$d_out" LC_ALL=C awk '
    function ingest(raw, st,   n, lines, i, inrows, line, id, p) {
      n = split(raw, lines, "\n")
      inrows = 0
      for (i = 1; i <= n; i++) {
        if (lines[i] ~ /^tasks\[/) { inrows = 1; continue }
        if (!inrows) continue
        if (lines[i] !~ /^[ \t]/) { inrows = 0; continue }
        line = lines[i]
        sub(/^[ \t]+/, "", line)
        id = line; sub(/,.*/, "", id)
        p = line; sub(/.*,/, "", p); gsub(/"/, "", p)
        if (p !~ /^[0-4]$/) p = "2"
        if (id == "") continue
        if (!(id in status)) {
          count++
          order[count] = id
          status[id] = st
          prio[id] = p
        }
      }
    }
    BEGIN {
      count = 0
      ingest(ENVIRON["FM_QO_H"], "held")
      ingest(ENVIRON["FM_QO_Q"], "queued")
      ingest(ENVIRON["FM_QO_I"], "in_flight")
      ingest(ENVIRON["FM_QO_D"], "done")
      for (i = 1; i <= count; i++) {
        id = order[i]
        printf "%s\t%s\t%s\n", id, status[id], prio[id]
      }
    }
  '
}

# Print the active explicit queue order (one id per line), keeping only tasks
# currently queued or held in this home's backlog. Closed, running unheld
# in-flight, and vanished ids drop out silently. Exit 2 on unreadable files.
fm_queue_order_active() {  # <home-dir> <data-dir> <config-dir>
  local home_dir=$1 data_dir=$2 config_dir=$3 raw classified
  raw=$(fm_queue_order_read_raw "$data_dir") || return $?
  [ -n "$raw" ] || return 0
  classified=$(fm_queue_order_backlog_classify "$home_dir" "$data_dir" "$config_dir") || return $?
  [ -n "$classified" ] || return 0
  FM_QO_RAW="$raw" FM_QO_CLASS="$classified" LC_ALL=C awk '
    BEGIN {
      n = split(ENVIRON["FM_QO_CLASS"], cl, "\n")
      for (i = 1; i <= n; i++) {
        if (cl[i] == "") continue
        k = split(cl[i], f, "\t")
        if (k >= 2 && (f[2] == "queued" || f[2] == "held")) {
          active[f[1]] = 1
        }
      }
      m = split(ENVIRON["FM_QO_RAW"], rl, "\n")
      for (i = 1; i <= m; i++) {
        id = rl[i]
        if (id != "" && (id in active)) print id
      }
    }
  '
}

# Validate a candidate replacement queue order (newline-separated task ids;
# empty text is valid and clears the explicit order). Prints one clear refusal
# reason on stdout and returns 1 when invalid; prints nothing and returns 0
# when valid.
fm_queue_order_validate() {  # <home-dir> <data-dir> <config-dir> <candidate-text>
  local home_dir=$1 data_dir=$2 config_dir=$3 text=$4 classified reason
  # Strip one optional trailing newline so stdin lines round-trip cleanly.
  text=${text%$'\n'}
  [ -n "$text" ] || return 0
  if ! classified=$(fm_queue_order_backlog_classify "$home_dir" "$data_dir" "$config_dir" 2>/dev/null); then
    printf 'cannot read this home'\''s backlog to verify task ids\n'
    return 1
  fi
  reason=$(FM_QO_TEXT="$text" FM_QO_CLASS="$classified" LC_ALL=C awk '
    BEGIN {
      n = split(ENVIRON["FM_QO_CLASS"], cl, "\n")
      for (i = 1; i <= n; i++) {
        if (cl[i] == "") continue
        k = split(cl[i], f, "\t")
        if (k >= 2) status[f[1]] = f[2]
      }
      m = split(ENVIRON["FM_QO_TEXT"], lines, "\n")
      for (i = 1; i <= m; i++) {
        id = lines[i]
        if (id == "") {
          printf "contains an empty line; pass one task id per line or an empty value to clear\n"
          exit 0
        }
        if (id ~ /^\./ || id ~ /[^A-Za-z0-9._-]/) {
          printf "contains an invalid task id '\''%s'\''\n", id
          exit 0
        }
        if (id in seen) {
          printf "lists duplicate task id '\''%s'\''\n", id
          exit 0
        }
        seen[id] = 1
        if (!(id in status)) {
          printf "names unknown task id '\''%s'\'' (not in this home'\''s backlog)\n", id
          exit 0
        }
        if (status[id] == "done") {
          printf "names closed task id '\''%s'\'' (already done)\n", id
          exit 0
        }
        if (status[id] == "in_flight") {
          printf "names in-flight task id '\''%s'\'' (only queued and held tasks can be ordered)\n", id
          exit 0
        }
      }
    }
  ')
  if [ -n "$reason" ]; then
    printf '%s\n' "$reason"
    return 1
  fi
  return 0
}

# Home-local lock for data/queue-order writers (fm-settings.sh and
# fm-procevent-attention.sh). Stale pid directories are reclaimed.
fm_queue_order_lock() {  # <data-dir>
  local dir="$1/.queue-order.lock" waited=0 pid
  mkdir -p "$1" 2>/dev/null || return 1
  while ! mkdir "$dir" 2>/dev/null; do
    pid=$(cat "$dir/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf -- "$dir" 2>/dev/null || true
      continue
    fi
    [ "$waited" -lt 100 ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$dir/pid"
  FM_QUEUE_ORDER_LOCK_DIR=$dir
}

fm_queue_order_unlock() {
  [ -z "$FM_QUEUE_ORDER_LOCK_DIR" ] || rm -rf -- "$FM_QUEUE_ORDER_LOCK_DIR" 2>/dev/null || true
  FM_QUEUE_ORDER_LOCK_DIR=
}

# Atomically replace <data-dir>/queue-order with <content> (one id per line;
# empty string writes an empty file). Refuses symlinks and non-regular files.
fm_queue_order_write_atomic() {  # <data-dir> <content>
  local data_dir=$1 content=$2 path tmp
  path=$(fm_queue_order_path "$data_dir")
  if [ -L "$path" ]; then
    printf 'data/queue-order is a symlink and cannot be written\n' >&2
    return 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    printf 'data/queue-order is not a regular file\n' >&2
    return 1
  fi
  mkdir -p "$data_dir" 2>/dev/null || {
    printf 'cannot create data directory %s\n' "$data_dir" >&2
    return 1
  }
  tmp=$(mktemp "$data_dir/.queue-order.XXXXXX") || {
    printf 'cannot create temporary file in %s\n' "$data_dir" >&2
    return 1
  }
  if [ -f "$path" ]; then
    cp -p -- "$path" "$tmp" || { rm -f -- "$tmp"; return 1; }
  else
    chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp" || { rm -f -- "$tmp"; return 1; }
  fi
  if [ -n "$content" ]; then
    case "$content" in
      *$'\n') ;;
      *) content="${content}"$'\n' ;;
    esac
  fi
  if printf '%s' "$content" > "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Place <task-id> into <data-dir>/queue-order for an Attention-page release:
#   - `now` (Do it now): position 1 (front of the explicit order).
#   - `next` (Next): right after any leading priority-0 (Do it now) items in
#     the explicit order (and when the explicit order is currently empty, after
#     any existing queued priority-0 items in backlog order so a manual
#     priority-0 item is not jumped).
# Existing closed/vanished ids drop out, and <task-id> is moved rather than
# duplicated. Safe to replay.
fm_queue_order_promote() {  # <home-dir> <data-dir> <config-dir> <task-id> <now|next>
  local home_dir=$1 data_dir=$2 config_dir=$3 task_id=$4 mode=$5
  local path raw classified next_content rc=0
  fm_queue_order_id_safe "$task_id" || {
    printf 'unsafe task id: %s\n' "$task_id" >&2
    return 1
  }
  case "$mode" in
    now|next) ;;
    *) printf 'unknown promote mode: %s\n' "$mode" >&2; return 1 ;;
  esac
  path=$(fm_queue_order_path "$data_dir")
  if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
    printf 'data/queue-order is a symlink or not a regular file\n' >&2
    return 1
  fi
  fm_queue_order_lock "$data_dir" || {
    printf 'could not acquire queue-order lock\n' >&2
    return 1
  }
  if ! raw=$(fm_queue_order_read_raw "$data_dir") \
    || ! classified=$(fm_queue_order_backlog_classify "$home_dir" "$data_dir" "$config_dir"); then
    fm_queue_order_unlock
    return 1
  fi
  next_content=$(FM_QO_RAW="$raw" FM_QO_CLASS="$classified" FM_QO_TASK="$task_id" FM_QO_MODE="$mode" LC_ALL=C awk '
    BEGIN {
      task = ENVIRON["FM_QO_TASK"]
      mode = ENVIRON["FM_QO_MODE"]
      n = split(ENVIRON["FM_QO_CLASS"], cl, "\n")
      p0_count = 0
      for (i = 1; i <= n; i++) {
        if (cl[i] == "") continue
        k = split(cl[i], f, "\t")
        if (k >= 2) {
          st[f[1]] = f[2]
          pr[f[1]] = (k >= 3) ? f[3] : "2"
          if (f[2] == "queued" && pr[f[1]] == "0" && f[1] != task) {
            p0_count++
            p0_list[p0_count] = f[1]
          }
        }
      }
      m = split(ENVIRON["FM_QO_RAW"], rl, "\n")
      ac = 0
      for (i = 1; i <= m; i++) {
        id = rl[i]
        if (id == "" || id == task) continue
        if ((id in st) && (st[id] == "queued" || st[id] == "held")) {
          ac++
          act[ac] = id
        }
      }
      if (mode == "now") {
        print task
        for (i = 1; i <= ac; i++) print act[i]
      } else if (ac == 0) {
        for (i = 1; i <= p0_count; i++) print p0_list[i]
        print task
      } else {
        inserted = 0
        for (i = 1; i <= ac; i++) {
          if (!inserted && pr[act[i]] != "0") {
            print task
            inserted = 1
          }
          print act[i]
        }
        if (!inserted) print task
      }
    }
  ') || rc=$?
  if [ "$rc" -eq 0 ]; then
    fm_queue_order_write_atomic "$data_dir" "$next_content" || rc=$?
  fi
  fm_queue_order_unlock
  return "$rc"
}
