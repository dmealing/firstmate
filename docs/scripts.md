# The bin/ toolbelt

The first mate drives these; interactive entrypoints work by hand too, while `*-lib.sh` files are sourced helpers.
Each row is one purpose clause only: the script's own header comment is the authoritative description of its behavior, flags, and contracts, so read the header before first use.
If you have changed away from the firstmate home in an interactive shell, invoke these scripts by absolute path through the repo's `bin/` directory; the scripts self-locate internally after they start.
The shared no-mistakes gate lifecycle boundary is summarized in [architecture.md](architecture.md#no-mistakes-gate-authority-boundary), while `docs/sessionstart-nudge.md` covers the silent session-open hook use; `fm-gate-refuse-lib.sh`'s header owns its exact contract.

| Script                   | Purpose                                                                              |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `fm-session-start.sh`    | Compose lock, bootstrap, and wake drain into the single ordered session-start digest |
| `fm-sessionstart-nudge.sh` | Print the native session-start hook nudge when the primary has not already run the digest |
| `fm-sessionstart-run.sh` | Route a native session-open hook to the full digest, a context re-emit, or the nudge |
| `fm-operational-input.sh` | Construct and parse the canonical cross-language operational-input protocol |
| `fm-bootstrap.sh`        | Detect toolchain and fleet problems, report home-local record inconsistencies when `config/record-hygiene` is present, run the locked session-start sweeps, and install approved tools |
| `fm-startup-network.sh`  | Run session start's network checks and inactive-outcome scan off its blocking path, retaining reports and durable findings |
| `fm-fleet-sync.sh`       | Refresh project clones with safe fast-forwards, self-heals, `STUCK:` reports, branch pruning, and bounded recovery from an orphaned `.git/packed-refs.lock` |
| [`fm-fleet-snapshot.sh`](../bin/fm-fleet-snapshot.sh) | Print structured fleet snapshots and home summaries |
| `fm-home-summary-refresh.sh` | Atomically publish this home's structured summary ledger                         |
| `fm-fleet-ledger.sh`     | Append the opt-in fleet activity ledger's records ([contract](fleet-ledger.md))      |
| `fm-fleet-read.sh`       | Print read-only JSON of a task's screen, validation, commits, PR checks, or change digest, or a home's gate runs, change digests, queue order, or estate hold status ([contract](fleet-reads.md)) |
| `fm-settings.sh`         | List, read, validate, and change one home's documented settings as JSON or TOON ([contract](configuration.md#settings-command-binfm-settingssh)) |
| `fm-fleet-view.sh`       | Render the fleet snapshot as a human Markdown view                                   |
| `fm-state-card.sh`       | Print the bounded, byte-stable state card a fresh decision conversation reads, projected from the fleet snapshot's home summary |
| `fm-router.sh`           | Class a wake event by a fixed rule table with no model, and log the verdict; only the opt-in dispatcher acts on it |
| `fm-dispatcher.sh`       | Run the opt-in, model-free service that gives each wake to a script or to one fresh decision conversation ([contract](dispatcher.md)) |
| `fm-dispatcher-lib.sh`   | One owner of the rule for who owns a home's wakes, and of the dispatcher's records    |
| `fm-decision.sh`         | Decide one dispatched event, then journal and acknowledge it                          |
| `fm-decision-lib.sh`     | Build a decision's message and read its result, shared by the live path and the replay |
| `fm-followup.sh`         | Record, list, and fire what to look at again on a task's state or at a time           |
| `fm-look.sh`             | Book a repeat look again by script when none of its recorded facts changed            |
| `fm-start-gate-lib.sh`   | Run the home's own start gate for a worker start or relaunch made by a dispatcher decision |
| `fm-catch-up.sh`         | Tell the live session, when the captain types, what was decided since                 |
| `fm-decision-replay.sh`  | Replay a home's recorded wake events through fresh read-only decision conversations, logging commands instead of running them, within a spend budget |
| `fm-bearings-snapshot.sh` | Project the bounded remote-ledger fleet snapshot to compact TOON; `--include-prs` adds live GitHub enrichment |
| `fm-bearings-board.sh`   | Build and arm the stable interactive `/bearings lavish` fleet board                  |
| `fm-lavish-url.sh`       | Capture a website into an armed Lavish review and route its feedback to a project backlog |
| `fm-secondmate-reconcile.sh` | Queue Bearings reconcile requests for later supervision delivery and ask each mismatched home through its durable inbox with a per-home cooldown |
| `fm-update.sh`           | Guarded self-update of firstmate and local or remote secondmate homes, reconciling redundant divergence and classifying every live mate left on the target commit for restart or fallback nudge; `--live` only prints the commit each home runs |
| `fm-secondmate-restart.sh` | Persist open conversational work, then restart eligible second mates or report the fallback outcome |
| `fm-secondmate-restart-lib.sh` | Shared second-mate restart capability and persistence-request contract |
| `fm-estate-hold.sh`      | Put a registered local second mate on hold (`finish` or `stop`), resume it, or report estate hold status ([configuration](configuration.md#secondmate-estate-hold-stateestate-holdjson)) |
| `fm-estate-hold-lib.sh`  | Single owner of the per-secondmate `state/estate-hold.json` record, read/write/clear helpers, and running-worker count |
| `fm-on.sh`               | Execute one tracked Firstmate command in a configured remote secondmate home, using its job worker except for the doctor bootstrap |
| `fm-remote-job-lib.sh`   | Shared bounded remote job queue, worker readiness, LaunchAgent contract, and filesystem-composed PATH |
| `fm-remote-job-worker.sh` | Long-lived remote queue worker for tracked `fm-*.sh` commands in the account runtime |
| `fm-remote-job-reap-orphans.sh` | Stop remote job workers left running by a pruned code root, never one whose checkout still exists |
| `fm-remote-doctor.sh`    | Check, and with `--fix` repair, one remote account's [second-mate readiness](remote-secondmates.md#readiness-repair-and-the-human-steps) |
| [`fm-backlog-handoff.sh`](../bin/fm-backlog-handoff.sh) | Move queued backlog items into a secondmate home; its header owns route-specific wake outcomes and retries |
| `fm-backlog-receive.sh`  | Idempotently ingest one confined remote handoff outbox through tasks-axi             |
| `fm-captain-hold.sh`     | Hold tasks for the captain, record the captain's answers, gate investigation completion, settle declared holds from forge PR evidence, and report record divergence between the status log and the backlog |
| `fm-decision-hold.sh`    | One-release compatibility shim mapping the retired decision commands onto fm-captain-hold.sh |
| `fm-notes-audit.sh`      | Run the report-only notes audit on the home's local pi model, refusing without one, and say when the biweekly Sunday run is due |
| `fm-ask-freshness.sh`    | Check, when the opt-in freshness gate is enabled, that every triage-report row's timestamp is within the allowed age before the row becomes a captain ask |
| `fm-brief.sh`            | Scaffold ship (explicit `--mode`, plus the project's registered `--forge` and `--pr`), scout, secondmate-charter, and Herdr-lab briefs, with Captain's intent and Firstmate spec subsections on ship/scout |
| [`fm-change-digest-lib.sh`](../bin/fm-change-digest-lib.sh) | Own the ship worker's change digest instruction, the default change types, the merge-time flag read, and firstmate-measured provenance ([meaning](change-digest.md)) |
| [`fm-dod-lib.sh`](../bin/fm-dod-lib.sh) | Own ship/scout worker role scope, ship definitions of done, the named-head reachability gate on ship `done:` acceptance, and the no-mistakes `--intent` contract |
| `fm-brief-heading-lib.sh` | Single owner of reading a brief's sections, shared by the `--intent` contract, spawn and promotion validation, and `fm-dispatch-resolve.sh` |
| `fm-herdr-lab.sh`        | Provision and guardedly operate an isolated, never-default Herdr lab session         |
| `fm-herdr-lab-viewer.py` | The pty engine behind `fm-herdr-lab.sh viewer`: one real foreground Herdr client on a non-zero window grid |
| `fm-hc-lab.sh`           | Provision and guardedly operate an isolated, never-default herdr-core (`hc`) lab session with a fleet-state tripwire and a serve/hold daemon sweep |
| `fm-lab-home.sh`         | Mint disposable lab homes and manage their isolated tmux socket directories       |
| `fm-live-lab.sh`         | Build and operate a disposable live supervision lab; see its header for usage and readiness contract |
| `fm-install-herdr.sh`    | Install CI's exact-version Herdr pin with official asset URL, SHA-256, and protocol checks |
| `fm-install-hc.sh`       | Install the pinned, checksum-verified herdr-core (`hc`) build used by the tests-hc lane and operators |
| `fm-install-treehouse.sh`| Install CI's exact-version Treehouse pin for real-Herdr E2E that needs spawn worktrees |
| `fm-herdr-ci-cleanup.sh` | Snapshot and tear down only job-owned `fm-lab-*` sessions in the Herdr CI lane       |
| `fm-hc-ci-cleanup.sh`    | Snapshot and tear down only job-owned `fm-hclab-*` sessions in the herdr-core CI lane |
| `fm-rex-marks.sh`        | Opt-in: turn each Rex task's latest status into one badge and notification on its pane, plus validation progress and an optional tint (`plan`, `sync`, `clear`); the watcher runs `sync` each poll while the option or a cached record exists, and cleanup runs `clear` |
| `fm-osc7501.sh`          | Launch-driven [OSC 7501 worker status bridge](configuration.md#osc-7501-worker-status-reporting); its header owns commands and reporting rules |
| `fm-test-run.sh`         | Behavior-test runner: selection, portable lanes, bounded concurrency, budgets, coverage guard, timing/JSON; refuses to execute in the repository primary checkout when `FM_TASK_ID` marks a task worker |
| `fm-ci-budget-warn.sh`   | Emit a warning-only annotation when a CI lane's measured command time crosses twenty minutes |
| `fm-test-isolation-proof.sh` | Concurrent isolation harness and portable candidate set owner |
| `fm-ensure-agents-md.sh` | Manually initialize project agent-memory files (see the helper's header and help) |
| `fm-capacity.sh`         | Report of open lanes against the optional `config/lane-capacity` target, or a measured `auto` budget, and host headroom for queued-work dispatch; `--publish` writes this home's `state/lane-capacity.json`, and `--spawn-gate` is the opt-in spawn check |
| `fm-lane-vitals-lib.sh`  | Read-only host vitals and per-lane process attribution behind `fm-capacity.sh`'s auto budget (Linux, macOS, the Windows host from WSL2, and native Windows under Git Bash/MSYS) |
| `fm-validation-admit.sh` | Bounded wait for machine headroom (a machine-wide start spacing, then load and available memory) that a ship worker runs before starting a new validation run, plus the `fm-private-names.sh` pre-validation refusal |
| `fm-private-names.sh`    | Unified pre-publish privacy scanner for public repos (added lines, filenames, commit messages, branch names, and PR-text redaction), skipping real binary payloads and never printing any matched value |
| `fm-public-privacy.sh`   | Manage machine-wide Git 2.54+ config-based privacy hooks (`install`, `status`, `remove`), run commit/push hooks with report-only/enforce scoping, and wrap `gh` to blank private text in public PRs |
| `fm-deploy.sh`           | Decide whether a project's merged work goes live by itself, and hand the deploy to the estate that owns it ([switch](configuration.md#automatic-deploys-configauto-deploy)) |
| `fm-gate-skip.sh`        | Decide whether a small, safe change in a `config/gate-skip-projects` project may skip the `no-mistakes` gate using triage's structured fields and default-branch tests/lint, and log every skip to `state/gate-skips.jsonl` (`check`, `record-pr`, `list`) |
| `fm-host-probe-lib.sh`   | Shared host load, core, and memory probes for `fm-capacity.sh` and `fm-validation-admit.sh` |
| `fm-guard.sh`            | Warn on primary-checkout tangles, main-session pending wakes, and unhealthy supervision |
| `fm-primary-scope-lib.sh` | Shared task-worker exclusion and marker-or-plain-checkout primary-home predicate for tracked hooks |
| `fm-session-lock-lib.sh` | Shared session-lock ownership from harness ancestry, a trusted Claude session id, on Windows/Git Bash a published harness pid, or an agy rewaker's secret-bound delegate in a `config/agy-async` home, for fm-lock.sh and the Claude Stop auto-arm, plus the reclaim verdict recovery callers apply, the ps-free identity fallback behind it, and the read-only lock inspection behind `fm-lock.sh status` and `fm-inbox.sh ready` |
| `fm-procinfo.py`         | Read one pid's ppid, comm, and args through macOS kernel syscalls when the `ps` binary cannot execute |
| `fm-claude-stop-autoarm.sh` | Claude Stop/StopFailure `asyncRewake` hook; see [watcher continuity](watcher-continuity.md#claude-stop-hook) |
| `fm-turn-wait.sh`        | Declare what a turn waits on from the captain, and check it when the turn ends        |
| `fm-turnend-guard.sh`    | Shared primary turn-end guard predicate so no turn ends blind (docs/turnend-guard.md) |
| `fm-turnend-guard-grok.sh` | Grok Stop-hook adapter for the primary turn-end guard                              |
| `fm-progress-sweep.sh`   | Read-only orphan predicate and `--clear` heartbeat auto-clear for paused/finished jobs with no live session and refused merged cleanups in a home with `config/progress-sweep`; `--recover` relaunches a stalled worker once in every home and records it as stalled if that fails |
| `fm-compact-room.sh`    | Read-only measurement of the working room each local Claude session gets between compactions, run by the watcher's check sweep (see [configuration.md](configuration.md#compaction-working-room)) |
| `fm-kimi-turnend-hook.sh` | Surgically install or remove Kimi's guarded global crew turn-end hook                |
| `fm-arm-pretool-check.sh` | Stable PreToolUse transport for the watcher-arm command policy (docs/arm-pretool-check.md) |
| `fm-arm-command-policy.mjs` | Semantic owner of the watcher-arm PreToolUse policy (docs/arm-pretool-check.md)   |
| `fm-permission-hook.sh`  | PermissionRequest hook that settles a permission prompt by `config/permission-prompts` ([contract](permission-prompts.md)) |
| `fm-permission.sh`       | List and answer the permission prompts sessions are stopped at, and read the record of past ones ([contract](permission-prompts.md)) |
| `fm-permission-lib.sh`   | Shared records of waiting and finished permission prompts, sourced by both scripts above |
| `fm-rm-pretool-check.sh` | PreToolUse hook that refuses a possibly-empty-variable `rm` before Claude Code prompts for it (docs/rm-guard.md) |
| `fm-rm-command-policy.mjs` | Semantic owner of the rm-guard policy and its rewrite (docs/rm-guard.md) |
| `fm-subagent-pretool-check.sh` | Primary-home delegation-shape PreToolUse guard (docs/subagent-guard.md) |
| `fm-supervision-instructions.sh` | Render the session-start primary-harness supervision block or the one-line repair instruction |
| `fm-home-seed.sh`        | Transactionally provision a local secondmate home and maintain `data/secondmates.md` |
| `fm-remote-home-seed.sh` | Register and provision a whole secondmate home on an SSH-reachable host              |
| `fm-remote-readiness-lib.sh` | Shared remote second-mate readiness gate: check and, when needed, repair then re-check through `fm-remote-doctor.sh` |
| [`fm-project-origin-lib.sh`](../bin/fm-project-origin-lib.sh) | Accepted origin-form owner shared by both remote provisioning boundaries |
| `fm-spawn.sh`            | Spawn crewmates, scouts, `id=repo` batches, and secondmates on the resolved harness and runtime backend |
| [`fm-approval-failover.sh`](../bin/fm-approval-failover.sh) | Save a captain-approved managed-approval fallback and recover a worker after observed defeated bypass |
| `fm-git-strip-ai-trailers.sh` | Strip known AI commit trailers at commit-msg time and install that hook, plus any forge=external push guard and the private-names pre-push check, for a fleet launch |
| `fm-git-push-guard.sh`  | Refuse a forge=external task's pushes to the shared origin and of task-prefixed branches, and write its per-task guard record ([design](external-review-forge.md)) |
| `fm-backend.sh`          | Runtime-backend selection, meta helpers, selector resolution, and operation dispatch |
| `fm-backend-hometag-lib.sh` | Shared per-installation home-tag derivation for zellij tab, cmux workspace, and tern session titles |
| `fm-composer-lib.sh`     | Single fleet-wide owner of composer shapes, capability-aware screen classification, and verdicts |
| `fm-agent-process-lib.sh` | Backend-neutral harness-process name classifier shared by recovery-grade adapters |
| `fm-agy-process-lib.sh`  | agy (Antigravity CLI) process identity shared by harness detection, the session-lock ancestry walk, and agent liveness |
| `fm-abacusai-lib.sh`     | Abacus AI CLI adapter's owned pieces: per-task hook settings, launch screen gate, and the one version-pinned interrupt screen read (see the [adapter reference](../.agents/skills/harness-adapters/references/harness/abacusai.md)) |
| `fm-abacusai-exec.sh`    | Launch boundary for an Abacus AI CLI worker: clears inherited Claude markers, pins the environment, then replaces itself with `abacusai` |
| `backends/tmux.sh`       | Verified tmux session-provider adapter                                               |
| `backends/herdr.sh`      | Herdr session-provider adapter with its own required CI lane                         |
| `backends/zellij.sh`     | Experimental zellij session-provider adapter                                         |
| `backends/orca.sh`       | Experimental Orca backend adapter owning both worktree and terminal                  |
| `backends/cmux.sh`       | Experimental cmux session-provider adapter                                           |
| `backends/paseo.sh`      | Experimental Paseo session-provider adapter                                          |
| `backends/rex.sh`        | Experimental Rex session-provider adapter                                            |
| `backends/t3code.sh`     | Experimental T3 Code adapter driving the agent session through `fm-t3-mcp.mjs`       |
| `backends/tern.sh`       | Experimental tern session-provider adapter                                           |
| `fm-config-push.sh`      | Push declared inherited local material to live local or remote secondmates and send the placement-specific config reread when changed |
| `fm-project-mode.sh`     | Resolve a project's registered delivery posture, forge binding, PR-text binding, or ship-branch prefix from `data/projects.md` for fleet sync, home seeding, and the forge and PR-text agreements a ship spawn or scout promotion applies |
| `fm-forge-detect.sh`     | Propose a clone's forge binding from its origin remote for project-add intake, never recording it |
| [`fm-merge-local.sh`](../bin/fm-merge-local.sh) | Fast-forward a `local-only` task's local landing branch (its recorded base branch, else the default branch) to the approved recorded commit |
| `fm-review-diff.sh`      | Review a crewmate branch or resolved PR head against the authoritative base          |
| `fm-marker-lib.sh`       | Compatibility entry point for the from-firstmate carrier owned by `fm-operational-input.sh` |
| `fm-task-inbox-lib.sh`   | Single owner of durable steering-inbox records, acknowledgement, doorbells, and the delivery-attempt ladder |
| `fm-task-inbox-ack.sh`   | Acknowledge steering-inbox records by moving them into `handled/` and writing their receipt, so no model turn is spent on it (`fm-task-inbox-lib.sh` owns the layout) |
| `fm-pending-reply-lib.sh` | Parent-owned secondmate pending-reply expectations, recovery, and keyed escalation lifecycle |
| `fm-secondmate-report.sh` | Optional helper that resolves the parent channel itself and appends a correlated status or document-pointer report, with opt-in child results ([configuration](configuration.md#correlated-reply-child-state-configreply-child-state)) |
| `fm-extension.mjs`       | Bind, inspect, verify, and strictly invoke trusted external process-event adapter packages |
| `fm-extension-launch-barrier.mjs` | Publish one exact static core-owned invocation group before package code runs |
| `fm-t3-mcp.mjs`          | T3 Code `/mcp` client: captain-run sign-in, capability gate, and the thread verbs the t3code adapter calls (docs/t3code-backend.md) |
| `fm-t3-answer.sh`        | Read or answer a recorded T3 worker's pending questions                              |
| `fm-t3code-codex-env.sh` | Manage the T3 environment overlay on tracked Codex project configuration              |
| `fm-extension.sh`        | Expose extension binding commands through the tracked shell and remote-home command boundary |
| `fm-procevent.sh`        | Register, supervise, capture, classify, acknowledge, and safely retire built-in or explicitly bound process-event sources |
| `fm-procevent-remote-reply.sh` | Relay the remote-secondmate status stream through non-destructive process-event deltas |
| `fm-procevent-quota.sh`  | Wake Firstmate when tracked quota drops below a threshold, is exhausted, or cannot be polled |
| `fm-procevent-when.sh`   | Fire a trust-bound deterministic action at most once when its registered condition holds, then wake with the outcome |
| `fm-procevent-quarterdeck.sh` | Run the per-home answer listener for opt-in Quarterdeck: relay captain answers into the keyed intake and write results back ([contract](quarterdeck.md)) |
| `fm-quarterdeck.sh`      | Publish this home's captain calls to opt-in Quarterdeck, serve its server, and re-check aged calls ([contract](quarterdeck.md)) |
| `fm-quarterdeck-install.sh` | Install one Quarterdeck commit, refusing an unapproved work database upgrade or a change with an open captain question ([contract](quarterdeck.md#installing-a-new-version)) |
| `fm-quarterdeck-lib.sh`  | Shared helpers for Quarterdeck flag reading, home identity and its claim, CLI name, and item keys, sourced by `fm-quarterdeck.sh` and `fm-procevent-quarterdeck.sh` |
| `fm-procevent-attention.sh` | One-release compatibility wrapper delegating to `fm-procevent-quarterdeck.sh` ([contract](quarterdeck.md)) |
| `fm-attention.sh`        | One-release compatibility wrapper delegating to `fm-quarterdeck.sh` ([contract](quarterdeck.md)) |
| `fm-attention-lib.sh`    | One-release compatibility wrapper exposing legacy `fm_attention_*` helpers backed by `fm-quarterdeck-lib.sh` ([contract](quarterdeck.md)) |
| `fm-gate-refuse-lib.sh`  | Shared gate-context lifecycle boundary for real and lab homes                      |
| `fm-watch-arm.sh`        | Verified home-scoped watcher arm wrapper with loud cycle endings and bounded lifecycle ledger |
| `fm-codex-stop-park.sh`  | Register native Codex sessions under the [Stop park configuration](configuration.md#codex-native-stop-park-configcodex-stop-park) and park supervision in the asynchronous Stop hook, delivering wakes through the native thread queue |
| `fm-watch-checkpoint.sh` | Run one bounded foreground watcher checkpoint for Codex-style supervision            |
| `fm-watch.sh`            | Singleton-safe watcher: absorb benign wakes, detect stalled local-secondmate wake queues, and exit on actionable ones |
| `fm-watch-doorbell.sh`   | Shared producer helper for [fast watcher wake](configuration.md#fast-watcher-wake-configwatch-fast-wake) |
| `fm-watch-key-lib.sh`    | Shared per-window watcher marker identity for the watcher and away daemon             |
| `fm-inactive-reconcile.sh` | Reconcile long-inactive direct crewmate terminal outcomes without forge access |
| `fm-afk-contract.sh`     | Own the away-or-quiet record's posture, schema, entry, read-back, archive, and cross-subsystem authority lock |
| `fm-afk-start.sh`        | Run the common sourceable away-mode daemon entry in the foreground                      |
| `fm-afk-launch.sh`       | Own away/quiet entry (same-turn record write, then read-back), exit, rollback, and any backend terminal lifecycle |
| `fm-afk-return.sh`       | Own deterministic return shutdown, the return brief, catch-up evidence, and the firstmate-actionable blocker gate |
| `fm-supervisor-target-lib.sh` | Resolve the shared supervisor target and backend for the daemon and launcher       |
| `fm-supervise-daemon.sh` | Presence-gated away-mode sub-supervisor: self-handle routine wakes, guard injection by the detected primary harness, escalate batched digests, alert on failed delivery |
| `fm-crew-state.sh`       | Print one deterministic current-state line for a crew                                |
| `fm-nm-run-lib.sh`       | Single owner of shared no-mistakes run-attribution primitives and rules             |
| `fm-pipeline-spend.sh`   | Attribute a task's no-mistakes pipeline spend to the task and keep it in the private spend ledger |
| `fm-local-run-log-lib.sh` | Single owner of the `fm-local-run.v1` ledger of local-model (pi) worker runs ([configuration.md](configuration.md#local-worker-run-log)) |
| `fm-tangle-lib.sh`       | Shared default-branch resolution and primary-checkout tangle classification          |
| `fm-timeout-lib.sh`      | Single owner of hard-bounded command execution and its fallback watchdog |
| `fm-gh-budget-lib.sh`    | Single owner of the machine-wide GitHub poll budget, rate-limit back-off, and conditional-read cache |
| `fm-timing-lib.sh`       | Single owner of the deferred network stage's per-step elapsed-time records, inert unless a run asks for them |
| `fm-supervision-lib.sh`  | Shared in-flight-work-without-fresh-watcher-beacon predicate                         |
| `fm-ff-lib.sh`           | Shared guarded fast-forward/reconcile helper for origin pulls and secondmate syncs, with durable divergence markers |
| `fm-lock-lib.sh`         | Shared "is this git lock provably abandoned?" proof used by teardown and fleet-sync   |
| `fm-config-inherit-lib.sh` | Shared primary-to-secondmate inherited local-material propagation and config-reread delivery |
| `fm-tasks-axi.sh`        | Run `tasks-axi` against this home's backlog from any working directory               |
| `fm-plan-parent-lib.sh`  | Give a new backlog item its parent epic in the Quarterdeck Plan through `work-axi`, and report whether an estate's project list is owned by the Plan |
| `fm-plan-questions-lib.sh` | Write captain questions, answers and holds straight to the Quarterdeck Plan, with the waiting file for when it is away ([contract](quarterdeck.md#questions-in-the-plan)) |
| `fm-plan-session-lib.sh` | Record a session's end in the Quarterdeck Plan before teardown or relaunch, falling back to the waiting file |
| `fm-plan-refresh.sh`     | Copy this home's records into the Quarterdeck Plan in the background, right after a change, then log each differing project, estate, or approval item by name |
| `fm-plan-start-lib.sh`   | Ask the Plan whether a queued task may start before it is spawned, and record every refusal and skipped check |
| `fm-plan-checks-lib.sh`  | List a task's Plan checks in its launch brief, and pass the worker's answers to the Plan when the task finishes |
| `fm-tasks-axi-lib.sh`    | Shared backlog-backend selector, `tasks-axi` compatibility probe, and ready/held queue ordering |
| `fm-queue-order-lib.sh`  | Shared reader, validator, lock, atomic writer, and Do-it-now/Next promoter for per-home `data/queue-order` ([contract](configuration.md#queue-order-dataqueue-order)) |
| `fm-backlog-transition-lib.sh` | Pair task-record changes with their backlog transitions (close, retain, and keep-branch park) and replay interrupted transitions |
| `fm-quota-axi-lib.sh`    | Shared `quota-axi` compatibility floor and quota snapshot schema validation           |
| `fm-crew-dispatch-lib.sh` | Single owner of `config/crew-dispatch.json` validation, run by `fm-bootstrap.sh` at session start and by `fm-settings.sh` before a write |
| `fm-credential-source-lib.sh` | Single owner of the declared credential-source schema and its adapters, read by `fm-dispatch-resolve.sh` and checked by `fm-bootstrap.sh` |
| `fm-quota-choose.sh`     | Choose the first candidate with known positive quota from an ordered harness:model list |
| `fm-vendor-auth-probe.sh`| Run one hard-bounded, non-destructive authentication probe of a named vendor CLI and report the fact |
| `fm-wake-drain.sh`       | Present and acknowledge the current actor's claimed wake rows alongside status, outcome-backstop, decision, divergence, supervision-host outcome, recovery, and supervision checks; `--close-if-drain-only` and `--auto-merge-if-ready` close provably drain-only attended wakes and merge eligible green PRs without a model turn ([supervision host](supervision-host.md#attended)) |
| `fm-wake-grant.sh`       | Serialize Pi supervision-branch wake-row claim activation, publication, release, and deactivation |
| `fm-wake-lib.sh`         | Shared durable wake queue, recovery generations, portable locks, and watcher identity/health helpers |
| `fm-path-lib.sh`         | Fork-free `dirname`/`basename` equivalents with no source-time side effects             |
| `fm-classify-lib.sh`     | Shared wake classification, durable keyed-decision folds and scans, unread status selection, home-owned status-append ranges, and bounded latest-event snapshots |
| `fm-send.sh`             | Steer a task via a durable inbox record plus doorbell (`--no-decision` records a quiet note with no doorbell until it is overdue), or send a supported key or typed harness invocation through the recorded backend |
| `fm-branch-prompt.sh`    | Emit the shared supervision branch's byte-stable system prompt, or with `--decision` the fixed prompt of a fresh decision conversation ([pi-supervision-branch.md](pi-supervision-branch.md), [supervision-host.md](supervision-host.md)) |
| `fm-branch-outcome.sh`   | Own the supervision branch's append-only outcome store, cursors, bounded status-coverage indexes, and session-start replay |
| `fm-lease.sh`            | Claim, release, inspect, and sweep per-task supervision leases                       |
| `fm-lease-lib.sh`        | One owner of the supervision lease contract and the main-only role-partition guards  |
| `fm-control.sh`          | Agent lifecycle control plane: allowlisted `interrupt`, `exit`, and transactional `relaunch` verbs for an exact task id ([agent-control.md](agent-control.md)) |
| `fm-control-lib.sh`      | One executable owner of the control-plane verb allowlist, per-harness interrupt/exit mechanics, per-backend capability, and the endpoint-absence proof both `exit` and `relaunch` read |
| `fm-busy-lib.sh`         | Single owner of the semantic busy-state contract: verdicts, source attribution, per-harness sources, and the optional Pi model-stream evidence and ordering contract |
| `fm-busy-event.sh`       | The only writer of task busy and progress evidence under the contract in `fm-busy-lib.sh`; its header and help own lifecycle and optional stream operations |
| `fm-tmux-lib.sh`         | Shared tmux pane primitives for composer capture, verified submit, and the submit-time busy check |
| `fm-peek.sh`             | Print a bounded tail of a crewmate endpoint                                          |
| `fm-check-register.sh`   | Bind an intentional custom watcher check to its current bytes                       |
| `fm-check-unregister.sh` | Retire a custom watcher check and its trust binding by validated task id            |
| `fm-check-lib.sh`        | Validate custom-check registrations, prepare private execution snapshots, and install an armed check with rollback on failure |
| `fm-watched-tools-lib.sh` | Single owner of `config/watched-tools.json` validation, run by `fm-tool-update-check.sh` and by `fm-settings.sh` before a write |
| `fm-tool-update-check.sh` | Report watched tooling with an update available, and updates installed but left inert by PATH order |
| `fm-startup-growth-check.sh` | Daily metadata-only growth check for startup memory and tracked startup/instruction surfaces |
| `fm-usage-warner.sh`     | Opt-in macOS threshold warner that notifies once when a configured Claude usage window crosses its percentage |
| `fm-pr-lib.sh`           | Own canonical task and PR validation, the branch-to-PR lookup shared by teardown and the PR health monitor, plus private atomic PR-poll publication, merge-notification identity, and retirement |
| `fm-pr-poll.sh`          | Provide the byte-static watcher program for validated pull-request, merge-request, and Gerrit-change poll sidecars; reports merged or post-ready degradation for GitHub checks, GitLab head pipelines, and merge-train drops (see [GitLab merge watch](gitlab-merge-watch.md)) |
| `fm-contributions.sh`    | Observe owned contributions, retain exact-head judgments, measure required actors, and wake on maintainer signals plus opted-in issue replies or configured review-bot signals |
| `fm-pr-health.sh`        | Opt-in: enroll owned PRs; wake once per latest commit for conflicts, failing checks, and author actions; record maintainer-gated CI and missing required reviews without waking the task, using GitHub notifications plus a fallback sweep. Each further report needs its own config file (see [configuration.md](configuration.md#pr-health-monitor-configpr-health-monitor)) |
| `fm-pr-follow.sh`        | Opt-in: record PRs and merge requests the captain explicitly asked to follow, then write each state change as one direct transcript line without a model turn (see [configuration.md](configuration.md#explicit-pr-follows-configpr-follow)) |
| `fm-park.sh`             | Park a ship lane whose PR or MR only awaits human review from a verified clean state, relaunch a fresh worker on review activity, and clean it up on merge (see [configuration.md](configuration.md#park-on-review)) |
| `fm-idle-exit.sh`        | Stop an idle worker in a long declared wait or an idle local secondmate to free memory, then relaunch it through `fm-control.sh` when needed (see [configuration.md](configuration.md#idle-session-exit-configidle-exit)) |
| `fm-pr-check.sh`         | Record validated task `pr=` and `pr_head=` values, then atomically arm a static merge poll that also wakes on degraded ready PR/MR states (GitHub checks, GitLab pipelines, and merge-train drops) when `config/pr-degraded-watch` is present; refuses GitHub drafts and persistent secondmate records (see [architecture.md](architecture.md)); refuses a foreign-owner GitHub PR whose live body fails its guard unless `--body-reviewed`; `scan`, run by the watcher's check sweep when `config/pr-register-scan` is present, records a task's ready `done:` PR when no `pr=` exists, its matching poll is missing, or it replaces one its status log named |
| `fm-review-check.sh`    | Record a forge=external task's validated `review=` and `review_head=` without arming a merge watch ([design](external-review-forge.md)) |
| `fm-external-review-lib.sh` | Shared readers for the forge=external review tool adapter, ready-URL pattern, backup remote, and remote URLs |
| `fm-pr-merge.sh`         | Record PR metadata, merge a task's canonical full GitHub, GitLab, or Forgejo URL, refuse a Gerrit change because firstmate never submits one, then refuse an outcome it cannot prove landed or queued |
| `fm-pr-state.sh`         | Read-only: print one line per GitHub pull-request blocker it can see, reporting on checks that have reported rather than verdicting merge-readiness |
| `fm-pr-reviewers.sh`     | Read-only: suggest reviewers from GitHub's own author mapping of recent commits on a pull request's changed files, never requesting one |
| `fm-merge-outcome-lib.sh` | Publish a confirmed merge's durable, role-routed supervision outcome                 |
| `fm-merge-authority-lib.sh` | Resolve merge authority at the gate, persist it against the accepted canonical PR, and identity-check its later poll consumption |
| `fm-parent-channel-lib.sh` | Resolve a secondmate home's parent channel and append a captain-facing outcome line to it at most once |
| `fm-promote.sh`          | Promote a scout task in place to a protected ship task with an explicit delivery mode, write the ship instructions carrying that mode's definition of done, append a `working:` status line recording that the design step finished and the build started, and supersede the task's brief so a later relaunch cannot revive stale scout delivery text |
| `fm-teardown.sh`         | Fail-closed teardown: return landed ship worktrees, retire finished or paused unmerged ship or scout copies while keeping or saving their branches, archiving status and resume notes, and parking or creating backlog items (`--keep-branch --reason`), protect scout commits on ordinary cleanup, and retire secondmate homes |
| `fm-harness.sh`          | Detect the running harness, resolve crew or secondmate harness, model, and effort, and validate the native-only `ultra` effort |
| `fm-lock.sh`             | Per-home firstmate session lock                                                      |
| `fm-x-lib.sh`            | Shared Relay config, relay, and reply-threading helpers                              |
| `fm-x-poll.sh`           | One bounded Relay poll: stash newly offered mentions, emit their once-only wake, and raise queued public-followup rejection wakes at least once |
| `fm-x-reply.sh`          | Post or dry-run preview a composed Relay reply or follow-up                          |
| `fm-x-dismiss.sh`        | Dismiss a skipped Relay mention at the relay without replying                        |
| `fm-x-link.sh`           | Link a spawned task to its originating Relay mention in task meta                    |
| `fm-x-followup.sh`       | Detect, post, and cap completion follow-ups for a Relay-linked task                  |
| `fm-public-followup-lib.sh` | Shared Relay gate, mirrored deliverable validation, open-loop state, locking, and private transport paths |
| `fm-public-followup.sh`  | Brief, reconcile, and deliver typed public commitments, surface refusals, then rechain or retire retained loops |
| `fm-public-followup-emit.sh` | Validate and report one typed terminal work result into its owning home, or stage it when that home is remote |
| `fm-public-followup-collect.sh` | Read and retire the typed terminal results a remote work home staged for the home that owes the public reply |
| `fm-inbox.sh`            | The captain's out-of-band capture surface: queue a note (optionally idempotent by request id, with optional `about`, `thread`, and `origin` headers), announce or repair its wake, record durable primary replies (with the same optional headers), re-raise notes that still owe an answer, and emit bounded receipts and primary-readiness JSON |
| `fm-mail.sh`             | General-purpose mail plane: read unseen IMAP mail, send one SMTP message, or surface new mail as a `check` wake via `poll` (configuration in the home's gitignored `.env`) |
| `fm-mail.py`             | The IMAP/SMTP engine behind `fm-mail.sh` |
| `fm-mail-check.sh`       | Standing received-mail poll: `arm` registers a watcher check that runs `fm-mail.sh poll` on the watcher cadence (new mail still wakes via the poll; the check's own line also wakes unless the poll is a proven no-op), `disarm` removes it |
| `fm-topic.sh`            | Give a topic session a clean channel to firstmate: queue an origin-tagged request through `fm-inbox.sh` and read firstmate's answer back ([topic-sessions.md](topic-sessions.md)) |
| `fm-voice-relay.py`      | Hold the spoken conversation on this host, answer from the records, and hand real work to `fm-inbox.sh` ([voice-relay.md](voice-relay.md)) |
| `fm-voice-client.py`     | The laptop end of the spoken interface: capture, playback, and turn timing over SSH; audio devices unverified |
| `fm_voice_frame.py`      | The wire format both machines share, copied to the laptop beside the client          |
| `fm_voice_records.py`    | What a spoken answer may read, and the handover that queues real work                |
