#!/usr/bin/env bash
# Drives the real `fm-park.sh tick` in lab homes. Only the forge is stood in for:
# a `gh` that records which PR was read, optionally stalls, then answers with an error.
# Args: <code-root> <scratch-dir>
set -u
ROOT=$1 S=$2
mkdir -p "$S/fakebin"
cat > "$S/fakebin/gh" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in number=*) printf '%s\n' "${a#number=}" >> "$VISITS" ;; esac; done
[ -z "${DRAIN_STDIN:-}" ] || cat >/dev/null
sleep "${STALL:-0}"
exit 1
SH
chmod +x "$S/fakebin/gh"

make_home() { # <name> parked|unparked <id>...
  local lab=$S/$1 kind=$2 n=0 id; shift 2
  rm -rf "$lab"; "$ROOT/bin/fm-lab-home.sh" create "$lab" >/dev/null || exit 90
  NAMES=()
  for id in "$@"; do
    n=$((n+1)); NAMES[n]=$id
    printf '%s\n' "kind=ship" "pr=https://github.com/example/repo/pull/$n" > "$lab/state/$id.meta"
    if [ "$kind" = parked ]; then
      printf '%s\n' "pr=https://github.com/example/repo/pull/$n" head=abc "parked_at=$(date +%s)" > "$lab/state/$id.review-park"
    else
      : > "$lab/state/$id.check.sh"; : > "$lab/config/park-on-review"
    fi
  done
  LAB=$lab
}
tick() { # <locale>
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE LC_ALL="$1" FM_HOME="$LAB" \
    VISITS="$LAB/visits" PATH="$S/fakebin:$PATH" "$ROOT/bin/fm-park.sh" tick </dev/null >/dev/null 2>&1
}
names() { local n out=; while read -r n; do out+="${NAMES[n]} "; done; printf '%s' "${out:-(none) }"; }
cursor() { cat "$LAB"/state/.review-park-tick-next"$1" 2>/dev/null || echo '(cleared)'; }

for loc in en_US.UTF-8 C; do
  for kind in parked unparked; do
    echo "## $kind lanes lane, lane-a, lane2; locale $loc; each forge read outlasts the tick's budget for them"
    make_home "$kind-$loc" $kind lane lane-a lane2
    suffix= stall=3
    # Unparked lanes get the full tick (the parked pass has nothing to do).
    [ $kind = unparked ] && { suffix=-unparked; stall=5; }
    for t in 1 2 3 4 5 6; do
      : > "$LAB/visits"; STALL=$stall FM_PARK_TICK_SECS=4 tick "$loc"
      echo "tick $t read: $(names < "$LAB/visits")| resume at: $(cursor "$suffix")"
    done
  done
done

echo "## numeric ids 9, 10, 100; saved lane 9"
make_home numeric parked 9 10 100
echo 9 > "$LAB/state/.review-park-tick-next"
FM_PARK_TICK_SECS=10 tick en_US.UTF-8
echo "one complete tick read: $(names < "$LAB/visits")| resume at: $(cursor '')"

echo "## the command run by each visit reads all of stdin"
make_home drain parked lane lane-a lane2
DRAIN_STDIN=1 FM_PARK_TICK_SECS=10 tick en_US.UTF-8
echo "one complete tick read: $(names < "$LAB/visits")| resume at: $(cursor '')"

echo "## saved lane no longer exists (lane-b)"
make_home gone parked lane lane-a lane2
echo lane-b > "$LAB/state/.review-park-tick-next"
FM_PARK_TICK_SECS=10 tick en_US.UTF-8
echo "one complete tick read: $(names < "$LAB/visits")| resume at: $(cursor '')"
