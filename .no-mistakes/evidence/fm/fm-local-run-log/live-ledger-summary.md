# Live ledger rows (real fm-spawn/fm-control/fm-park/fm-teardown, real tmux, real pi 1.10.0 against a localhost model emulator; GitHub emulated by a local gh script)
task_id | event | outcome | initial>final | model | prior_harnesses | moved_off_pi | steers
pi-park-a1 | park | parked | pi>pi | local/qwen-b | pi:local/qwen-a | false | 2
pi-park-a1 | park | parked | pi>pi | local/qwen-b | pi:local/qwen-a | false | 2
pi-park-a1 | teardown | merged | pi>pi | local/qwen-b | pi:local/qwen-a | false | 2
pi-switch-b2 | switched | switched | pi>claude | default | pi:local/qwen-a | true | 0
pi-switch-b2 | teardown | discarded | pi>claude | default | pi:local/qwen-a | true | 0
pi-open-g7 | teardown | landed | pi>pi | local/qwen-b |  | false | 0
pi-local-e5 | teardown | local-main | pi>pi | local/qwen-a |  | false | 0
pi-scout-c3 | teardown | completed | pi>pi | local/qwen-a |  | false | 0
pi-con-j4 | teardown | discarded | pi>pi | local/qwen-a |  | false | 0
pi-con-j1 | teardown | discarded | pi>pi | local/qwen-a |  | false | 0
pi-con-j2 | teardown | discarded | pi>pi | local/qwen-a |  | false | 0
pi-con-j3 | teardown | discarded | pi>pi | local/qwen-a |  | false | 0
pi-mate-m1 | teardown | discarded | pi>pi | local/qwen-a |  | false | 0

# Emulator requests received from the real pi workers (by model)
     11 "model": "qwen-a"
      4 "model": "qwen-b"

# How each row was produced
- pi-park-a1: spawn on qwen-a (no row), relaunch to qwen-b (no row, history kept), 2 steers, park (row 1), record forced back to pending=1 and `fm-park.sh tick` settled it (row 2; the duplicate comes from that forced state), merged on the emulated forge, teardown (merged).
- pi-switch-b2: spawn on pi, relaunch to claude (switched), teardown --force (discarded). config/local-worker-log=off was set and had no effect.
- pi-open-g7: PR recorded, forge made unreadable, teardown logged `landed`, not `merged`.
- cl-only-f6 (claude only): teardown added no row.
- pi-link-h8: ledger replaced by a symlink; warning, symlink target untouched, teardown completed.
- pi-con-k1: ledger lock held past 5s; warning, no row, teardown completed.
- pi-con-j1..j4: four concurrent teardowns, four intact rows.
- pi-mate-m1: second lab home with .fm-secondmate-home=lab-mate wrote to the same ledger.
