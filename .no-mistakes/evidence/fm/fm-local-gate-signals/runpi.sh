#!/usr/bin/env bash
# usage: runpi.sh <label>  -- one real pi run against the running synthetic server
CASE=/mnt/scratch/fmlive/case.J7yVyH; H=$CASE/pi-text-edit/home; WT=$CASE/pi-text-edit/wt
rm -f "$H/state/pi-text-edit.turn-ended"; : > /mnt/scratch/fmlive/reqlog.jsonl
cd "$WT" && timeout 170 env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS PI_OFFLINE=1 FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" pi --agent-dir /mnt/scratch/fmlive/pi-agent --provider fakelocal --model fake-model -e "$H/state/pi-text-edit.pi-ext.ts" --no-builtin-tools -p "Add the export line to src/export.ts" </dev/null > "/mnt/scratch/fmlive/pi-run-$1.log" 2>&1
echo "[$1] pi exit=$?"
echo "requests: $(wc -l < /mnt/scratch/fmlive/reqlog.jsonl)"
echo "turn-ended touched: $(test -e $H/state/pi-text-edit.turn-ended && echo yes || echo no)"
echo "busy: $(cut -c1-110 $H/state/pi-text-edit.busy-state)"
