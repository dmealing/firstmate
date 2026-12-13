#!/usr/bin/env bash
# Runs inside `unshare -Urmpf --mount-proc`. Drives the real bin/fm-teardown.sh
# in a lab home while a mounted share is hung.
# Args: <code-root> <scratch-dir> <evidence-dir>
set -u
ROOT=$1 S=$2 EV=$3
export HOME=$S/home TMUX_TMPDIR=$S/tmux GIT_CONFIG_NOSYSTEM=1
unset TMUX TREEHOUSE_ROOT TREEHOUSE_DIR FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_GATE_REFUSE_BYPASS
mkdir -p "$HOME" "$TMUX_TMPDIR" "$S/shim" "$S/share"
git config --global user.email lab@example.invalid
git config --global user.name lab
git config --global init.defaultBranch main
cat > "$S/shim/lsof" <<EOF
#!/usr/bin/env bash
printf '%s lsof %s\n' "\$(date +%T)" "\$*" >> "$S/lsof-calls.log"
exec $(command -v lsof) "\$@"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$S/shim/no-mistakes"
printf '#!/usr/bin/env bash\nexit 1\n' > "$S/shim/gh"
cp "$S/shim/gh" "$S/shim/gh-axi"
REAL_TH=$(command -v treehouse)
if [ -n "${TREEHOUSE_PROBE:-}" ]; then
  # strace: record where the real `treehouse return` blocks. stub: skip it, to
  # see whether the rest of teardown still finishes.
  cat > "$S/shim/treehouse" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  [ "$TREEHOUSE_PROBE" != stub ] || { echo "(treehouse return stubbed)"; exit 0; }
  exec strace -f -qq -s 200 -e trace=%file,readlinkat -o "$S/treehouse.strace" "$REAL_TH" "\$@"
fi
exec "$REAL_TH" "\$@"
EOF
fi
chmod +x "$S/shim/"*
export PATH=$S/shim:$PATH

git init -q "$S/project"
git -C "$S/project" commit -q --allow-empty -m baseline
LAB=$S/lab
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 90
WT=$(cd "$S/project" && treehouse get --lease --no-fetch 2>"$S/treehouse-get.log") || exit 91
git -C "$WT" switch -q -c fm/task-x1
echo work > "$WT/work.txt"; git -C "$WT" add work.txt; git -C "$WT" commit -q -m work
git -C "$S/project" merge -q --ff-only fm/task-x1    # the task is merged
mkdir -p "$WT/sub" "$WT/gone" "$WT-sibling" "$S/tasktmp"
tmux new-session -d -s firstmate -n fm-task-x1 -c "$S" 'sleep 900'
printf '%s\n' window=firstmate:fm-task-x1 endpoint_task_id=task-x1 "worktree=$WT" \
  "project=$S/project" kind=ship mode=local-only spawn_gen=lab-task-x1 "tasktmp=$S/tasktmp" > "$LAB/state/task-x1.meta"
touch "$LAB/state/.last-watcher-beat"

declare -A P
start() { ( cd "$2" && exec sleep 900 ) >/dev/null 2>&1 & P[$1]=$!; }
start wt-root "$WT"
start wt-subdir "$WT/sub"
start wt-deleted-dir "$WT/gone"
start tasktmp "$S/tasktmp"
start sibling-dir "$WT-sibling"
( cd "$WT" && trap '' TERM && exec sleep 900 ) >/dev/null 2>&1 & P[wt-ignores-TERM]=$!
sleep 0.3
rmdir "$WT/gone"

python3 -I "$EV/slowshare.py" "$S/share" "$S/hang" "$S/ready" > "$S/fuse.log" 2>&1 &
for _ in $(seq 50); do [ -e "$S/ready" ] && break; sleep 0.1; done
[ -e "$S/ready" ] || { cat "$S/fuse.log"; exit 92; }
# A process whose cwd is on the share (CWD_ON_SHARE=1) is a second, stricter case.
[ "${CWD_ON_SHARE:-0}" != 1 ] || start cwd-on-share "$S/share"
sleep 0.3
touch "$S/hang"; sleep 0.3
echo "share hung: $(grep -c ' fuse ' /proc/self/mounts) fuse mount"
timeout 5 stat "$S/share" >/dev/null 2>&1; echo "stat of share: exit=$? (124 = hung)"
t0=$(date +%s); timeout "${LSOF_LIMIT:-120}" "$(PATH=${PATH#"$S/shim:"} command -v lsof)" -a -d cwd -Fpn >/dev/null 2>&1; rc=$?
echo "one system-wide lsof: exit=$rc after $(( $(date +%s) - t0 ))s"

if [ -n "${HANG_PROBE_AT:-}" ]; then
  ( sleep "$HANG_PROBE_AT"
    echo "--- still running after ${HANG_PROBE_AT}s; process tree:"
    ps -e --forest -o pid,ppid,stat,wchan:32,args | grep -v 'ps -e'
    for p in /proc/[0-9]*; do
      w=$(cat "$p/wchan" 2>/dev/null)
      case "$w" in *request_wait*|*fuse*) echo "blocked on the share: ${p#/proc/} $(tr '\0' ' ' < "$p/cmdline")" ;; esac
    done ) > "$S/hang-probe.log" 2>&1 &
fi
t0=$(date +%s)
# UNREADABLE_PROC=1 runs teardown in a child user namespace, so it may not read
# the cwd of the same-user processes above and cannot prove they are gone.
FM_HOME=$LAB ${UNREADABLE_PROC:+unshare -U --map-current-user} timeout "${TEARDOWN_LIMIT:-420}" "$ROOT/bin/fm-teardown.sh" task-x1 > "$S/teardown.out" 2>&1
rc=$?
echo "teardown exit=$rc after $(( $(date +%s) - t0 ))s"
echo "--- teardown output"; sed "s#$S#<scratch>#g" "$S/teardown.out"
echo "--- processes after teardown"
for name in wt-root wt-subdir wt-deleted-dir wt-ignores-TERM tasktmp sibling-dir cwd-on-share; do
  [ -n "${P[$name]:-}" ] || continue
  st=$(sed 's/.*) //' "/proc/${P[$name]}/stat" 2>/dev/null | cut -c1)
  case "$st" in ''|Z) echo "$name: gone" ;; *) echo "$name: alive" ;; esac
done
echo "--- task record: $([ -e "$LAB/state/task-x1.meta" ] && echo present || echo removed)"
echo "--- lsof invocations during teardown: $(wc -l < "$S/lsof-calls.log" 2>/dev/null || echo 0)"
cat "$S/lsof-calls.log" 2>/dev/null
echo "--- treehouse status"; (cd "$S/project" && timeout -s KILL 10 "$REAL_TH" status 2>&1 | sed "s#$S#<scratch>#g"); echo "(treehouse status pipeline exit=${PIPESTATUS[0]})"
tmux kill-server 2>/dev/null
exit 0
