#!/usr/bin/env bash
# fm-captain-hold.sh - deterministic mechanics for tasks held for the captain.
#
# The semantic policy is owned once by
# .agents/skills/captain-hold-lifecycle/SKILL.md. This script never reads
# report, visual-review, chat, or terminal prose to guess whether the captain
# owes an answer. The invoking agent decides what is genuinely waiting on the
# captain; this script supplies guarded creation, a durable record of what the
# captain actually said, the investigation completion gate, and the one
# keyed-answer intake every channel feeds.
#
# There is no separate decision type. A captain call is an ordinary backlog
# task held for the captain through this script's mandatory `hold` subcommand,
# and its identity is simply the task id. Older installs created derived
# `<origin>-decision-<key>` identities through bin/fm-decision-hold.sh; those
# rows are already plain task ids, so they keep working here unchanged, and
# the legacy inputs noted below resolve them without a migration.
# All backlog reads and mutations address the active home's configured data
# directory the way bin/fm-backlog-transition-lib.sh does, which keeps main-home
# and secondmate-home ownership aligned with the work that discovered the call.
#
# Usage:
#   fm-captain-hold.sh hold <task-id> --reason <reason> \
#     [--title <title>] [--repo <repo>] [--origin <origin-id>] [--until YYYY-MM-DD] \
#     [--needs decision|action] [--option <text>]... [--needs-words <choice>]... [--recommend <text>] [--new-question] \
#     [--goes-ahead <job>]... [--no-follow-ups] \
#     [--document <type>:<label>=<path-or-url>]... [--separate-question] [--topic <slug>] [--topic-title <title>] [--unrelated] [--check]
#   fm-captain-hold.sh mask   (text on stdin; unattachable local paths and pictures replaced)
#   fm-captain-hold.sh ready <task-id>
#   fm-captain-hold.sh answer <task-id> --decision-file <path> [--source <provenance>] [--release]
#   fm-captain-hold.sh reopen <task-id> --words-file <path> [--source <provenance>] [--hold-set <timestamp>] [--reason <fallback>] [--quarterdeck-key <key>] [--overrule-id <id>]
#   fm-captain-hold.sh reopen <task-id> --comment --words-file <path> [--until YYYY-MM-DD] [--source <provenance>] [--reason <fallback>]
#   fm-captain-hold.sh comment <task-id> --words-file <path> [--source <provenance>] [--comment-id <id>]
#   fm-captain-hold.sh supersede <task-id> --by <replacement-id>
#   fm-captain-hold.sh defer <task-id> --until YYYY-MM-DD
#   fm-captain-hold.sh pause <task-id> --reason <reason> [--until YYYY-MM-DD] [--asked <captain's words>]
#   fm-captain-hold.sh park <task-id> --decision-file <path> [--source <provenance>]
#   fm-captain-hold.sh pr-policy <task-id> <PR-url> <merged|closed|terminal> <close|release>
#   fm-captain-hold.sh settle-pr <task-id> <PR-url>
#   fm-captain-hold.sh answers [<legacy-origin> | --any-origin] --source <provenance>   (keyed answers on stdin)
#   fm-captain-hold.sh reconcile-requests --source-id <source-id> --source <provenance>   (task ids on stdin)
#   fm-captain-hold.sh bind <source-id> [<legacy-origin> | --any-origin]
#   fm-captain-hold.sh unbind <source-id>
#   fm-captain-hold.sh binding <source-id>
#   fm-captain-hold.sh complete <origin-id> (--none | <task-id>...)
#   fm-captain-hold.sh verify <origin-id>
#   fm-captain-hold.sh open <task-id> [--identity] [--distinguish-absent]
#   fm-captain-hold.sh answered-with <task-id> <text | --any | --closed-unanswered>
#   fm-captain-hold.sh diverged
#   fm-captain-hold.sh reconcile list
#   fm-captain-hold.sh reconcile close <task-id> --evidence-file <path> [--by <supervisor>] [--release]
#   fm-captain-hold.sh reconcile note <task-id> --note-file <path>
#
# `hold` places an existing task under an active captain hold, or creates the
# task first when no work item exists to hold (--title required to create; the
# optional --origin records provenance in the new task's body and supplies the
# default repo from that origin's metadata). Prefer holding the work item the
# question gates over minting a new row. Creating a missing row uses
# `tasks-axi add --kind captain`: that kind is backlog metadata, and the Beads
# adapter maps it to native issue type `task`. Captain holds have no due
# semantics (`--until` is the optional hold deferral), so the create waives
# Beads `due.required` through `BD_DUE_REQUIRED` rather than inventing a due
# date or registering a `types.custom` captain issue type. The command records
# a UTC `Captain hold set:` timestamp in the task body: repeating an active
# hold preserves the existing timestamp, while re-holding released work starts
# a new lifecycle. A task already closed is refused rather than reopened.
# `--origin` also records the origin on a `Captain hold origin:` body line, which
# `complete` and `verify` check. The reason may hold parentheses and line breaks:
# tasks-axi refuses them, so `hold` escapes them where it writes the reason and
# readers decode them (bin/fm-hold-reason-lib.sh owns the encoding). A question
# over 300 characters with no line break is refused and prints the layout to
# use: the question on the first line, a blank line, then two to four short
# points.
# `--until` records the captain's own deferral date through `tasks-axi hold
# --until`, so a "revisit later" answer is stored as a date instead of a live
# card.
# `--needs` records what the call asks of the captain on a `Captain hold needs:`
# body line: `decision` (the default when absent) for a choice, `action` for a
# step only the captain can take. Each repeatable `--option` adds one
# one-click choice to a `Captain hold options:` body line holding a JSON array
# of strings (at most 10, each one line of at most 200 bytes). An option written
# `<choice> => <consequence>` records only <choice> as the clickable answer and
# keeps <consequence> in a parallel `Captain hold consequences:` JSON array (an
# empty string where an option has none), which Quarterdeck shows as
# context. Each repeatable `--needs-words` names one <choice> whose answer needs
# the captain's own words, on a `Captain hold needs words:` JSON array that
# Quarterdeck gets as the option's `needsWords` mark; without it a repeated hold
# keeps the marks whose choice is still offered. A card that asks for an action,
# such as a look at a finished result, says what becomes of the follow-up work it
# lists. Each repeatable `--goes-ahead` names one follow-up job that goes ahead
# without the captain's yes (at most 10, each one line of at most 200 bytes), and
# `--no-follow-ups` says there are none; either is a JSON array on a `Captain hold
# goes ahead:` body line, and the card says it in plain words. A job that does
# need the yes is offered as an `--option` instead. These lines sit in
# the hold's leading header, before any resolution record, which is the only
# place bin/fm-fleet-snapshot.sh reads them; no prose is matched to guess them.
# Each repeatable `--document` attaches something the captain should see with the
# question, on a `Captain hold documents:` body line holding a JSON array (at most
# 10). It takes the form `firstmate-quarterdeck add --document` takes: the type is
# markdown, pdf, image, video, or webpage, and the source is a file or an http(s)
# URL. A file is recorded by its absolute path and must exist under this home's
# data/, the only place the page serves files from. Every local picture file the
# reason, options, consequences, or recommendation name, by path or by bare name,
# must match the file name or the label of an attached image document, one kept
# from an earlier hold included, because the captain cannot open a file name.
# Otherwise the hold is refused, naming each unmatched picture and printing the
# command to run. Named pictures that share a file name are told apart by their
# folder, as in before-home.png and after-home.png.
# Repeating an active hold without one of these flags keeps the recorded value, and
# passing one replaces only that value; a new hold lifecycle starts without them.
# `--recommend` records one `Recommendation: <text>` line in the same header,
# replacing any the current question already carries; without it that line stays.
# `ready` succeeds only for an open captain hold that can be put to the captain
# as it stands: an action (an older one that does not say what becomes of its
# follow-up work still counts), or a decision with at least two options and a
# recommendation. It names what is missing and changes nothing.
# With config/quarterdeck present, a new
# captain hold is checked before writing anything: an action needs `--needs
# action` and a word on its follow-up jobs (`--goes-ahead`, `--option`, or
# `--no-follow-ups`), as does new wording on an open action that has none; a
# decision must declare what it asks and pass the same `ready` check (at least two
# `--option` values and a `--recommend`); and any existing local
# file or folder under this home's `data/` named in the reason, options,
# consequences, or recommendation is refused unless that file is attached with
# `--document` (folders cannot be attached and are always refused). Put the
# question itself in `--reason`, and when there are several questions run `hold`
# once per question with its own task id, options, and recommendation, giving
# every question of one topic the same `--origin`. Repeating an already-open
# captain hold keeps working without those flags, and with neither flag file
# present behaviour is unchanged.
# With config/quarterdeck present, holding
# a task that is not already held for the captain but already records a captain
# resolution is refused, printing the newest recorded answer, unless
# `--new-question` says this is a genuinely new question; this keeps a sweep
# from re-marking an answered call. The same flag file publishes the hold to
# Quarterdeck after it is recorded (docs/quarterdeck.md owns that contract).
# One topic is one card: open captain calls that record the same `--origin` share
# a card, so a further question from that origin joins it. Holding a task id that
# is already held updates that question. Words are never compared.
# With config/quarterdeck present and a page
# command that cannot group (no `--topic`), one question gets one card instead: a
# new captain hold with `--origin` exits 3 without writing while another open
# captain call records the same origin, and names that call as
# `already asked: <task>`; the check and the write share one lock.
# `--separate-question` says this is a genuinely different question.
# `--topic <slug>` and `--topic-title <title>` group questions onto one shared
# Quarterdeck card even without an origin task, recording
# `Captain hold topic: <slug>` and `Captain hold topic title: <title>`.
# `--unrelated` says this question has nothing to do with its origin's other
# questions, so it gets a card of its own; it implies `--separate-question`,
# cannot be combined with `--topic`, and is recorded as a
# `Captain hold topic: none` body line, kept and dropped as the lines above are.
# `--check` stops after the checks that need no backlog, including picture names
# and, when Quarterdeck is on, the new-hold decision and local-path rules, and
# writes nothing.
#
# `defer` moves only the date of an open captain call: the hold-set stamp, the
# body, the reason, and any PR settlement policy stay as they are. Repeating the
# date already held succeeds and changes nothing.
#
# `comment` records words the captain wrote on an open captain call that do not
# answer it. The call, its date, and its reason stay as they are. The words go at
# the end of the body, each line quoted with `> `, under a `Captain comment:`
# line naming when, from where, and the comment id (else the words' digest), which
# makes a repeat a no-op. At most 65536 bytes are accepted.
#
# `pause` holds existing open work with `tasks-axi hold --kind parked`,
# encoding the reason through bin/fm-hold-reason-lib.sh like the other writers,
# with an optional `--until YYYY-MM-DD` date gate. It records no captain
# resolution (that is what `park` does) and publishes nothing on the parent
# channel. With questions in the Plan it also records the hold there, so it needs
# what ends the pause: a later day in `--until`, or the captain's own words in
# `--asked` when they asked for it. Without the Plan `--asked` changes nothing. Repeating `pause` is
# idempotent and may change the reason or date. A blank reason is refused here, by
# `hold`, and by a `defer` of a record that has none. Missing tasks, closed tasks,
# and tasks under an open captain hold are refused so pausing never silently
# withdraws a question.
#
# `park` is the "not sure I ever want this" answer. It records the captain's
# words in a resolution block with mode `parked`, through the same writer as
# `answer`, then replaces the captain hold with `tasks-axi hold --kind parked`
# whose reason is `captain <date>: not sure I ever want this`. The task stays in
# the backlog, is not dispatched, and is no longer a captain call. It is not
# attended-only, because a parked task stays held and no work resumes. An exact
# retry on a task already parked with the same words is an idempotent no-op.
#
# `answer` records the captain's exact words and resolves the call in the same
# act. A keyed answer through `answers` is recorded whole up to 8192 bytes of
# the one-line answer and refused above that, never shortened.
# `answer` requires a non-empty captain decision file of at most 12800 bytes, and
# takes `--source <provenance>` recording where the captain's words came from
# (`Answer source:` in the resolution block and the cause passed to
# Quarterdeck). While the captain call is open, `answer` and `park` refuse
# without it.
# With config/hold-answer-words present, it also refuses a file holding only
# an option selection (one letter or digit, bare, in parentheses, or followed
# by `.` or `)`, with any surrounding blanks), because the displayed option
# words must be recorded with it. It writes a resolution block while
# preserving the leading hold-set stamp until the close succeeds (the previous
# body is preserved and archived through tasks-axi --archive-body). It closes
# a question with `tasks-axi done` - or, with `--release`, lifts the hold with
# `tasks-axi unhold` so a captain-gated WORK item resumes without closing - and
# restores resolution-first body ordering. `--release` is attended-only: while
# the away-posture record exists (state/.afk-contract, or the daemon flag
# state/.afk, read as away; a quiet record is a present captain) it is refused
# before anything is written, so an unattended supervisor cannot free held work
# with its own words and then steer it; the captain releases the hold in an
# attended session. A closing answer without `--release` is not gated by
# posture. With questions in the Plan (docs/quarterdeck.md), an answer, a
# reconcile close, or a PR settlement without release closes only a row that is
# itself the question (`--kind captain`); work a question sits on stays open
# under a parked hold, and an exact retry of that is a no-op. An exact retry also completes unfinished ordering normalization and
# is idempotent only when its requested close mode matches the newest record;
# a changed decision or a mode mismatch is rejected.
# A re-held task may record a new answer on top. On a task already closed outside this script,
# `answer` records the missing resolution block (the old `repair` path) only
# when the task still carries the captain-hold provenance tasks-axi preserves
# through a close, so an ordinary finished task cannot be dressed up as an
# answered captain call. A hold that expired by date (`--until` in the past) is
# still answerable: the surviving hold annotations, not tasks-axi's live
# `held:` bit, prove the captain owned it.
#
# `reopen` restores a captain call after the captain overrules a supervisor
# close on Quarterdeck. It reopens a closed task (`tasks-axi reopen`), restores
# its captain hold and hold header metadata, records the captain's exact words
# as his above the prior resolution record (idempotent by `--overrule-id`, else
# by the words' digest while the task stays open; a replay of an interrupted
# reopen finishes it without a second note), restores the
# Quarterdeck item record so the reopened card is updated in place rather than
# duplicated, and republishes the hold.
# With `--comment` it instead restores a call that a comment closed by mistake:
# the task's newest resolution must be a captain answer (closed or released), the
# hold comes back with its reason and with `--until` or else the date it still
# carries, the words are recorded as a comment, and the task gets a new card.
#
# `supersede` records that a captain question was replaced by another question
# (<replacement-id>) carrying or awaiting the captain's answer. It writes a
# `Resolution mode: superseded` block with `Superseded by: <replacement-id>`,
# `Reconciled by: <supervisor>`, and its reconciliation evidence,
# closes an open decision-only (`kind: captain`) hold (settling the parent
# channel and Quarterdeck), and also works when the replaced row is already
# closed or already in the markdown Done archive. It refuses self-reference,
# cycles, missing or open non-captain/unanswered targets, unanswered closed
# targets, open non-decision source rows (so unfinished work is never closed),
# non-captain source rows, already-resolved closed rows, mismatched recorded
# origins when both rows record one, and pointing an already-superseded row at
# a different target; an exact retry is idempotent.
#
# ONE KEYED-ANSWER INTAKE, FED BY EVERY CHANNEL.
# "A keyed answer resolves its matching captain-held task" is a single
# capability, owned here and nowhere else. `answers` reads
# `<task-id>\t<answer>\t<label>[\t<mode>]` lines on stdin and resolves each named
# task through the very same `answer` path above, so every guard applies
# identically no matter which channel the answer arrived on. The key IS the
# task id - no identity arithmetic. With config/hold-answer-words present, an
# answer that is only an option selection (surrounding blanks ignored) needs
# the label carrying the option words as the captain saw them; a missing or
# blank label reports the row `skipped:` and
# feeds nothing, because missing words are never inferred. With that same flag,
# blank labels are omitted and a non-reconciled resolution record ends with one
# `Selected answer:` line only when it holds a single-line selection: the
# displayed label when present, else the answer, else a decision that is one
# line long. A multi-line decision with no `Answer:` or `Answer as shown to
# the captain:` line has no `Selected answer:` line.
# The optional fourth field selects the close:
# empty or `done` completes the task, `release` lifts the hold so held work
# resumes; anything else is skipped. A `release` line while the away-posture
# record exists is reported as `refused:` under the same attended-only rule as
# `answer --release` and feeds nothing. A key that names no task, a task that is
# not held for the captain, or a task already closed is reported as `skipped:`
# and feeds nothing. A replayed delivery whose answer digest and requested
# close mode both match the newest record is reported `closed:` and is a no-op;
# a mode mismatch is skipped. The command exits nonzero when any key was
# skipped. `--source` is provenance text recorded in the
# durable decision, never a behavior switch: this command has no per-channel
# branch and no knowledge of chat, review decks, or any transport.
# Legacy input: an optional positional origin (or a stored concrete-origin
# binding) makes a key that names no task fall back to the old
# `<origin>-decision-<key>` identity, so an in-flight pre-collapse channel
# keeps closing its rows; `--any-origin` and the stored `(any)` marker mean
# what an absent origin means and are accepted for the same reason.
#
# RECONCILE IS RESERVED AT THIS INTAKE, NOT FILTERED IN A CHANNEL.
# The exact answer value `reconcile` means "go re-check reality", never "the
# captain answered". `answers` matches it before it reads the close mode,
# visibly refuses it, and never passes it to `answer`, so no channel and no
# card-declared mode can turn it into a close, release, or request. A separate
# `reconcile-requests` intake verifies a captured source's binding before it
# records a durable request under `state/reconcile-requests/`.
#
# `reconcile` is the verify-then-decide half. `note` requires the pending
# request created by the captain's board selection; it appends one dated
# `Captain hold reconciled:` note and leaves the hold in place. `close` is the
# moot outcome: it works both on a pending board request and when a supervisor
# starts one directly with `--by <supervisor>` (never `captain`). Either way it
# requires `--evidence-file` with what made the question unnecessary, writes a
# `reconciled` resolution record carrying `Reconciled by: <supervisor>` under a
# `Reconciliation evidence:` label so it can never read as the captain's words,
# closes the task, and retires any pending request. With `--release` it takes back
# only the question: the hold is lifted and the work keeps its place and state,
# under the same attended-only rule as `answer --release`; a row that is itself
# the question is refused. A normal answer also retires
# any pending request because the call is settled.
# `list` is the read-only enumeration.
# `hold` also writes a `reconciled` record before a new lifecycle replaces a
# question whose Quarterdeck card is still open with no resolution recorded.
# docs/captain-hold-lifecycle.md owns the semantics.
#
# A channel's ONLY job is to turn whatever it received into those keyed lines
# and pipe them here. It must never map keys to tasks, build decision records,
# choose a close mode beyond what its card declared, or close anything itself.
#
# `bind`, `unbind`, and `binding` record that a captured-answer SOURCE feeds
# this intake, for any channel whose answers arrive detached from their origin
# (a process-event source id, for example). The binding is a private record
# under `state/decision-bindings/`; a source with no binding feeds nothing, so
# this whole path is opt-in per source and an unbound source behaves as if it
# did not exist. `bind` deliberately does not require the source to exist yet,
# so a channel can be bound BEFORE it is armed. The optional second argument
# exists only for legacy pre-collapse records and callers: a concrete origin is
# stored verbatim and used as the composition fallback above, and
# `--any-origin` stores the same `(any)` marker a plain `bind <source-id>`
# stores. `binding` prints the stored value verbatim and `answers` accepts it,
# so the process-event runner's feed seam is unchanged.
#
# `complete` is the shared investigation and visual-review completion gate.
# It attests, in the origin task's metadata, the reviewed inventory of
# captain-held tasks that carry the origin's unresolved captain calls.
# `--none` is an explicit semantic attestation that the just-reviewed surface
# has no unresolved captain call, and is refused while the origin still has an
# open keyed status decision. With a non-empty inventory, every listed task is
# verified durable (docs/captain-hold-lifecycle.md owns the inventory checks),
# is never the origin itself, and, when `hold --origin` recorded one, was held
# for this origin; a hold with no recorded origin is accepted on durability
# alone and named in the output,
# the inventory is unioned idempotently into the metadata, and every still-open
# keyed status decision is transferred to its durable owner with a
# `captain-held [key=...]` status close naming the inventory. Later review
# passes may add ids. A post-teardown visual review can complete against the
# surviving report and tasks without recreating task state.
# `verify` is read-only and is called by scout teardown, so teardown cannot
# erase a source before this gate has succeeded: every recorded inventory
# entry must still satisfy the same durability and origin checks as `complete`,
# and no keyed status decision may be open.
# `complete` and `verify` also read an entry that markdown Done retention moved
# into the configured Done archive, where it counts only through a recorded
# resolution or a `Superseded by:` pointer whose target chain ends in a row
# with a recorded captain answer (closed, or open and no longer captain-held);
# missing, still held, unanswered, origin-mismatched, or circular targets
# refuse; `supersede` is the only mutating subcommand that updates an archived
# row.
# Metadata compatibility: the attestation keeps the historical
# `decisions_reviewed=1` and `decision_keys=` keys, and an inventory entry that
# names no existing task resolves through the legacy `<origin>-decision-<entry>`
# identity, so pre-collapse metadata written by fm-decision-hold.sh verifies
# unchanged. An entry that exists as a task id is always that task. On the
# Beads backend an attested legacy markdown id that resolves to no task is
# accepted through the migrated row fm-hold-migration produced, found by the
# authoritative evidence first: a row whose notes carry the marker line
# "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>". Only when no row carries that line is the legacy id tried under
# the configured beads prefix, and that name-only guess is accepted solely for
# a single row still held for the captain; two such rows refuse rather than
# attest, and `complete` names each prefix-resolved row beside its attested
# legacy id so the guess stays auditable.
#
# `open` is the read-only predicate a mechanical closer asks before it may
# retire a task's row: is this task still an open captain call? Exit 0 means it
# is (not Done, hold kind captain), 1 means it is not, and 2 means the answer
# could not be established, so a caller that must never close a live call can
# treat "cannot tell" as its own case instead of as a no. With
# `--distinguish-absent`, an absent local task returns 3 instead of 1; a home
# with no backlog file counts as absent, because it records no captain calls.
# It prints nothing on these predicate results and mutates nothing, unless
# `--identity` asks it to print this call's
# LIFECYCLE identity, which it does on an exit 0 only. That identity - the
# hold-set stamp and the count of recorded answers - is what distinguishes two
# successive calls on one task id: re-holding released work starts a new
# lifecycle without necessarily touching the task's status log, so a consumer
# that bounds repeated work per call cannot use the task id alone.
# bin/fm-teardown.sh asks it before its automatic
# backlog close and, on 0, returns the row to Queued with its deliverable
# recorded instead (bin/fm-backlog-transition-lib.sh owns that transition), so
# holding the very work item a question gates is safe; only `answer` with the
# captain's words, evidence-backed `reconcile close`, or the opt-in PR policy
# below settles the call.
# bin/fm-watch.sh asks it when an ordinary
# crew task reaches a due stale alarm - its open backlog hold need not appear in
# the task's last status line - and on a 0 bounds repeated alarms from new pane
# hashes for the decision.
#
# `answered-with` is the read-only predicate a script asks before acting on an
# approval: is the task's newest resolution record the captain's own answer, and
# is that answer exactly <text>? It compares the record's decision digest with
# the digest of <text>, alone or as the keyed intake records it, so added words
# never count as the same answer. `--any` in place of <text> asks only whether
# the captain answered, in any words, a `park` included. `--closed-unanswered`
# asks whether the call is no longer open and its newest record is not the
# captain's (reconciled, superseded, or forge). It also reads the Done archive. Exit 0 means
# yes, 1 means no (including an absent task and a call that is open again), and
# 2 means the records could not be read.
#
# `diverged` is the read-only guard over the seam between the two records of
# one captain call. See "record divergence" beside command_diverged below.
#
# With config/hold-pr-settle present, pr-policy declares which forge events
# answer this particular hold. It adds the structured PR link and atomically
# records data/<task>/hold-pr-policy.json: schema fm-hold-pr.v1, task, url, on,
# action, fingerprint (SHA-256 of the shown reason, title without its structured
# links, hold-set timestamp and resolution count), occurrence.
# `close` asserts the task contains only the decision; `release` preserves
# unfinished work. `terminal` accepts either merge or unmerged closure.
# No policy is inferred from links or prose. Re-holding invalidates the policy,
# and editing the reason or title makes it stale; linking another PR does not.
# A policy that can no longer settle is removed: silently once the task is done
# or no longer a captain hold, and with a non-zero exit naming the cause when
# the question changed or the PR ended in the other terminal state.
# A `release` policy waits while the home is away, like `answer --release`, and
# a later settle-pr applies it. Only github.com PRs supported
# by the contribution observer qualify. settle-pr reads that observer's durable,
# validated terminal evidence, never caller-supplied state or a captain answer.
# It records forge-closed/forge-released reconciliation evidence before changing
# the task, and retries interrupted settlement without duplicating the record.
# Successful settlement removes the policy after parent-channel publication.
# Removing the presence flag disables policy registration and settlement.
#
# Resolution records: the block written into the body names this script, the
# decision digest (in every mode except superseded), and a `Resolution
# mode:` of answered, released, repaired, parked, reconciled, forge-closed,
# forge-released, or superseded (which carries `Superseded by: <task-id>`
# beside its reconciliation evidence).
# Records written by the retired fm-decision-hold.sh (routed,
# declined, answered, repaired) are recognized everywhere a record is read, so
# nothing already closed needs rewriting.
#
# Parent channel: inside a secondmate home a task held for the captain, and its
# answer, are captain-facing facts the moment they are recorded, so `hold`
# publishes `needs-decision [key=captain-hold-<task>-<n>] [for=captain]` and `answer` (and
# `answers`) the matching `resolved` line on the parent channel through
# bin/fm-parent-channel-lib.sh, whether or not the mate model appends anything.
# <n> is the count of resolution records the body already carries plus one, so
# a released and re-held task opens and closes a distinct parent decision with
# no new persisted state, and an exact retry republishes the same line, which
# the channel deduplicates against that key's latest line, so a hold re-dated
# back to an earlier `--until` is still delivered. A `hold --until` adds the
# structured `[until=YYYY-MM-DD]` field to that line, which the parent watcher's
# open-decision reminders read to keep the relayed key quiet until that date
# (bin/fm-watch.sh open_decision_reminder_tick). A main home has no channel and
# publishes nothing.
# The hold or answer is already durable in the backlog, so a channel that
# cannot be written is reported as `actionable:` on stderr rather than undoing
# the record; bin/fm-inactive-reconcile.sh's diagnostics name a broken binding.
#
# Quarterdeck: with config/quarterdeck
# present, every resolution that publishes a `resolved` parent line (answer,
# answers, park, PR settlement, and both reconcile outcomes that close) also
# settles the call's Quarterdeck item, `reconcile note` refreshes it, and
# `hold` publishes it, all through bin/fm-quarterdeck.sh. When Quarterdeck
# cannot be reached, the backlog record stays durable and a warning is reported
# as `actionable:` on stderr so the next sync retries it; when Quarterdeck
# answers and refuses a question (exit 2), `hold` undoes the backlog change,
# prints the refusal reason, and exits non-zero. With neither
# flag present each hook is one file test.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-plan-checks-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-plan-checks-lib.sh"

PARENT_HOLD_PUBLISHED=0
publish_parent_hold() {  # <task-id> <occurrence> <verb> <note> [until-date] [settle-reason] [settle-by] [settle-decision]
  local id=$1 occurrence=$2 verb=$3 note=$4 until=${5:-} settle_reason=${6:-} settle_by=${7:-} settle_decision=${8:-} head rc=0
  local -a settle_args=()
  PARENT_HOLD_PUBLISHED=0
  head="$verb [key=captain-hold-$id-$occurrence]"
  [ -z "$until" ] || head="$head [until=$until]"
  [ "$verb" != needs-decision ] || head="$head [for=captain]"
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "$head: captain hold $id: $(fm_parent_channel_clean_note "$note")" \
    "captain-hold-$id-$occurrence" || rc=$?
  case "$rc" in
    0|1) PARENT_HOLD_PUBLISHED=1 ;;
    *) printf 'actionable: task %s is held for the captain in this home but that did not reach the parent channel (rc=%s)\n' "$id" "$rc" >&2 ;;
  esac
  if [ "$verb" = resolved ]; then
    settle_args=(settle "$id" "$occurrence")
    [ -z "$settle_reason" ] || settle_args+=(--reason "$settle_reason")
    [ -z "$settle_by" ] || settle_args+=(--by "$settle_by")
    [ -z "$settle_decision" ] || settle_args+=(--decision "$settle_decision")
    [ "$settle_by" != captain ] || is_blank "$DECISION_TEXT" \
      || settle_args+=(--words "$(decision_words_from_text "$DECISION_TEXT")")
    quarterdeck_page "${settle_args[@]}"
  fi
}

default_supervisor_actor() {
  # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell like the other Quarterdeck helper reads.
  ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    fm_quarterdeck_actor "$FM_HOME" )
}

quarterdeck_enabled() { [ -e "$CONFIG/quarterdeck" ]; }

# True when this home writes its questions straight to the Plan
# (docs/quarterdeck.md, "Questions in the Plan").
questions_in_plan() {
  quarterdeck_enabled || return 1
  # shellcheck disable=SC1091 # Linted on its own.
  ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    fm_quarterdeck_questions_in_plan "$CONFIG" )
}

# Opt-in Quarterdeck (docs/quarterdeck.md) is a view rebuilt from
# this backlog, so a failure to update it is reported and never fatal.
QUARTERDECK_REFUSED=0
quarterdeck_page() {  # <subcommand> <args...>
  local rc=0
  quarterdeck_enabled || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-quarterdeck.sh" "$@" </dev/null >/dev/null || rc=$?
  case "$rc" in
    0) ;;
    2)
      QUARTERDECK_REFUSED=1
      case "$1" in
        work-*) printf 'actionable: Quarterdeck refused %s %s for the reason above; correct what it names and give the command again\n' "$1" "${2:-}" >&2 ;;
        *) printf 'actionable: Quarterdeck refused %s %s for the reason above; correct the question and ask again\n' "$1" "${2:-}" >&2 ;;
      esac
      ;;
    *) printf 'actionable: Quarterdeck was not updated for %s %s; the next supervision sync retries it\n' \
      "$1" "${2:-}" >&2 ;;
  esac
}

# Lift the pause a question took the place of; the Plan refresh only lifts holds
# it copied itself.
release_plan_pause() {  # <task-id> <replaced-hold-kind>
  case "$2" in parked|future|external) quarterdeck_page work-release "$1" "$2" ;; esac
}

CAPTAIN_META_LOCK=
CAPTAIN_META_LOCK_HELD=0
CAPTAIN_CONTROL_LOCK=
CAPTAIN_CONTROL_LOCK_HELD=0
CAPTAIN_ARCHIVE_LOCK=
CAPTAIN_ARCHIVE_LOCK_HELD=0
CAPTAIN_ORIGIN_LOCK=
CAPTAIN_BACKLOG_CHANGED=0
captain_hold_cleanup() {
  if [ "$CAPTAIN_ARCHIVE_LOCK_HELD" = 1 ]; then
    rm -f -- "$CAPTAIN_ARCHIVE_LOCK" || true
    CAPTAIN_ARCHIVE_LOCK_HELD=0
    CAPTAIN_ARCHIVE_LOCK=
  fi
  release_origin_lock
  if [ "$CAPTAIN_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_META_LOCK" || true
    CAPTAIN_META_LOCK_HELD=0
  fi
  if [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_CONTROL_LOCK" || true
    CAPTAIN_CONTROL_LOCK_HELD=0
  fi
  fm_afk_contract_lock_release || true
  # Last, with every lock released: the Plan copies what was just recorded.
  [ "$CAPTAIN_BACKLOG_CHANGED" = 0 ] \
    || FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-plan-refresh.sh" || true
}
trap captain_hold_cleanup EXIT

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-captain-hold: %s\n' "$*" >&2
  exit 1
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
  esac
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

# One lock for every new hold that declares an origin, so two of them cannot both
# find no other question. Taken before a task's control lock, never after it.
acquire_origin_lock() {
  fm_lock_acquire_wait "$STATE/.hold-origin.lock"
  CAPTAIN_ORIGIN_LOCK="$STATE/.hold-origin.lock"
}
release_origin_lock() {
  [ -z "$CAPTAIN_ORIGIN_LOCK" ] || fm_lock_release "$CAPTAIN_ORIGIN_LOCK" || true
  CAPTAIN_ORIGIN_LOCK=
}

acquire_task_control_lock() {  # <task-id>
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$1.lock"
  fm_lock_acquire_wait "$CAPTAIN_CONTROL_LOCK"
  CAPTAIN_CONTROL_LOCK_HELD=1
}

release_task_control_lock() {
  [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ] || return 0
  fm_lock_release "$CAPTAIN_CONTROL_LOCK"
  CAPTAIN_CONTROL_LOCK_HELD=0
  CAPTAIN_CONTROL_LOCK=
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

# The legacy derived identity older installs minted for a captain call.
# Kept only to resolve pre-collapse rows, metadata entries, and channel keys.
legacy_hold_id() {  # <origin-id> <key>
  printf '%s-decision-%s' "$1" "$2"
}

# The legacy any-origin binding marker. Slug validation rejects parentheses, so
# no real origin id or task id can collide with it.
BINDING_ANY='(any)'

DECISION_TEXT=''
DECISION_DIGEST=''
RESOLUTION_SOURCE=''
RESOLUTION_BY=''

is_blank() {  # <text>
  case "$1" in *[![:space:]]*) return 1 ;; esac
  return 0
}

# Surrounding blanks never turn a bare option into its displayed words.
is_option_selection() {  # <text>
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  case "$text" in
    [A-Za-z0-9]|\([A-Za-z0-9]\)|[A-Za-z0-9][.\)]) return 0 ;;
  esac
  return 1
}

# The longest captain answer a keyed channel records, and the room its decision
# file needs around it: the source and label (each up to 512 characters), the
# task id, and fixed words.
ANSWER_MAX_BYTES=8192
DECISION_MAX_BYTES=$((ANSWER_MAX_BYTES + 4608))

byte_count() {  # <text>
  printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' '
}

load_decision() {  # <path>; sets DECISION_TEXT and DECISION_DIGEST
  local path=$1 decision
  [ -n "$path" ] || fail "--decision-file is required"
  [ -f "$path" ] || fail "decision file does not exist: $path"
  decision=$(cat "$path")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ "$(byte_count "$decision")" -le "$DECISION_MAX_BYTES" ] \
    || fail "decision file exceeds $DECISION_MAX_BYTES bytes"
  if [ -f "$CONFIG/hold-answer-words" ] && is_option_selection "$decision"; then
    fail "decision file contains only option $decision; include the displayed option words"
  fi
  DECISION_TEXT=$decision
  DECISION_DIGEST=$(sha256_text "$decision")
}

# Mutations address the configured data directory's backlog from its root, the
# way bin/fm-backlog-transition-lib.sh addresses every transition, so a home
# with a relocated data directory keeps one backlog. The explicit --file file
# belongs to the markdown backend only; a non-markdown backend is addressed by
# the root's own tasks-axi configuration, exactly like the transition library's
# mutate path.
tasks_axi() {
  local data file root backend
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  root=$(fm_backlog_root "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
  backend=$(fm_tasks_axi_backend "$root") || return 2
  case "$1" in add|update|hold|unhold|done|reopen) CAPTAIN_BACKLOG_CHANGED=1 ;; esac
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
    (cd "$root" && tasks-axi "$@" --file "$file")
  else
    (cd "$root" && tasks-axi "$@")
  fi
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  tasks-axi hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

# Read one row into TASK_SHOW_OUTPUT; a non-zero return means the row is
# absent. A read that could not finish inside its bound is NOT absence, and
# every caller below would otherwise spend it as one - minting a duplicate task,
# skipping a keyed answer, or reporting a task that exists as missing. So the
# bound's own status stops the command instead, loudly and by name, and it
# leaves 124 intact rather than collapsing to fail's 1 so a caller running this
# inside a command substitution can still tell a wedged backend from a
# genuinely unknown id.
TASK_SHOW_OUTPUT=
task_show() {  # <id>; sets TASK_SHOW_OUTPUT
  local data status=0 reason
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  TASK_SHOW_OUTPUT=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null) || status=$?
  if [ "$status" -eq 124 ]; then
    reason=${TASK_SHOW_OUTPUT%%$'\n'*}
    printf 'fm-captain-hold: %s\n' \
      "${reason:-tasks-axi show $1 exceeded its backlog read bound}" >&2
    exit 124
  fi
  return "$status"
}

# Read one row into `show`, failing with <absence-message> only when the read
# genuinely failed; a read-bound hit (124) stops the command by name instead.
# task_show must be called in THIS shell, not inside a command substitution:
# it carries the row in TASK_SHOW_OUTPUT, which a subshell cannot hand back.
task_show_or_fail() {  # <id> <absence-message>; sets show
  task_show "$1" || {
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $1"
    fail "$2"
  }
  show=$TASK_SHOW_OUTPUT
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

# A shown scalar field arrives as a JSON-encoded bare string, which decode_json
# accepts only where the installed JSON::PP defaults allow_nonref on. Older
# libraries default it off and reject the whole value as "must be object or
# array", so ask for it explicitly rather than inheriting the local default.
decode_shown_value() {  # <shown-field>
  local value=$1
  case "$value" in
    \"*\")
      printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $value = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($value) if utf8::is_utf8($value);
        print $value;
      '
      ;;
    *) printf '%s' "$value" ;;
  esac
}

# Decode show-encoded scalar fields and normalize the empty marker.
show_field_value() {  # <show-output> <field>
  local value
  value=$(decode_shown_value "$(show_field "$1" "$2")")
  [ "$value" != '-' ] || value=''
  printf '%s' "$value"
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1"
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# A resolution record written by this script or by the retired
# fm-decision-hold.sh. Both carry the same leader-then-captain-decision shape.
body_has_resolution_record() {  # <task-body>
  case "$1" in
    *"Resolution recorded by fm-captain-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-decision-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-captain-hold."*"Reconciliation evidence:"*) return 0 ;;
  esac
  return 1
}

# The recorded decision digest of either record format, from the show-escaped
# body (multi-line bodies print as one quoted line with \n escapes). Records
# are prepended, so the first match is the newest record.
recorded_decision_digest() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Decision digest: "*) rest=${rest#*"Decision digest: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

# How many resolution records the shown body carries, in either record format.
resolution_record_count() {  # <task-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  printf '%s\n' "$body" \
    | grep -Ec '^Resolution recorded by fm-(captain|decision)-hold\.$' || true
}

# The newest record's `Resolution mode:` value; empty for a record predating it.
recorded_resolution_mode() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Resolution mode: "*) rest=${rest#*"Resolution mode: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

recorded_reconciled_by() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Reconciled by: "*) rest=${rest#*"Reconciled by: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

first_non_empty_line() {  # <text>
  local line
  while IFS= read -r line; do
    if ! is_blank "$line"; then
      sanitize_field "$line" | cut -c1-240
      return 0
    fi
  done <<<"$1"
}

# The captain's words in a recorded decision, whole: the displayed option label,
# else the Answer line, else the text itself.
decision_words_from_text() {  # <text>
  local lines=$'\n'$1 picked=''
  case "$lines" in
    *$'\nAnswer as shown to the captain: '*)
      picked=${lines##*$'\nAnswer as shown to the captain: '}
      picked=${picked%%$'\n'*} ;;
    *$'\nAnswer: '*)
      picked=${lines##*$'\nAnswer: '}
      picked=${picked%%$'\n'*} ;;
  esac
  ! is_blank "$picked" || picked=$1
  printf '%s\n' "$picked"
}

# One-line summary of a recorded decision file for Quarterdeck's --decision:
# those words, or the first non-empty line of a text with neither line. Never
# invents text when blank.
decision_summary_from_text() {  # <text>
  local words
  words=$(decision_words_from_text "$1")
  if [ "$words" = "$1" ]; then
    first_non_empty_line "$1"
  else
    sanitize_field "$words" | cut -c1-240
  fi
}

closed_answer_replay_mode_compatible() {  # <mode> <task-body>
  case "$1" in
    answered|repaired|routed) return 0 ;;
  esac
  return 1
}

# The record's label is what keeps an evidence-backed reconciliation from
# reading as the captain's own words. Reconciliation modes carry evidence;
# answer modes carry what the captain said.
# The question a record takes down, kept in it so `reopen` can ask it again.
held_question_lines() {  # <task-id>
  local until
  task_show "$1" || return 0
  [ "$(show_field_value "$TASK_SHOW_OUTPUT" hold_kind)" = captain ] || return 0
  printf 'Captain hold reason: %s\n' "$(show_field_value "$TASK_SHOW_OUTPUT" hold_reason)"
  until=$(show_field_value "$TASK_SHOW_OUTPUT" hold_until)
  [ -z "$until" ] || printf 'Captain hold until: %s\n' "$until"
}

resolution_block() {  # <mode> <task-id>
  local label='Captain decision:'
  local selected='' lines
  case "$1" in
    reconciled|forge-closed|forge-released) label='Reconciliation evidence:' ;;
  esac
  printf 'Resolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: %s\n' \
    "$DECISION_DIGEST" "$1"
  case "$1" in
    reconciled)
      [ -z "$RESOLUTION_BY" ] || printf 'Reconciled by: %s\n' "$RESOLUTION_BY"
      ;;
    answered|released|repaired|parked)
      [ -z "$RESOLUTION_SOURCE" ] || printf 'Answer source: %s\n' "$RESOLUTION_SOURCE"
      ;;
  esac
  held_question_lines "$2"
  printf '\n%s\n%s\n' "$label" "$DECISION_TEXT"
  [ -f "$CONFIG/hold-answer-words" ] || return 0
  case "$1" in
    reconciled|forge-closed|forge-released) return 0 ;;
  esac
  # The leading newline lets one pattern find a marker that opens the text.
  lines=$'\n'$DECISION_TEXT
  case "$lines" in
    *$'\nAnswer as shown to the captain: '*)
      selected=${lines##*$'\nAnswer as shown to the captain: '} ;;
    *$'\nAnswer: '*) selected=${lines##*$'\nAnswer: '} ;;
    $'\n'*$'\n'*) ;;
    *) selected=$DECISION_TEXT ;;
  esac
  selected=${selected%%$'\n'*}
  is_blank "$selected" || printf 'Selected answer: %s\n' "$selected"
}

# True when the newest resolution block in <decoded-body> records a captain
# answer or reconciliation evidence (and is not mode `superseded`).
body_newest_resolution_is_answer() {  # <decoded-body>
  printf '%s\n' "$1" | LC_ALL=C awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ {
      seen++
      if (seen > 1) exit
      in_block = 1
      next
    }
    in_block && /^Resolution mode: superseded$/ { superseded = 1; next }
    in_block && /^(Captain decision|Reconciliation evidence):$/ { answered = 1; exit }
    END { exit !(answered && !superseded) }
  '
}

# Target task id when the newest resolution block in <decoded-body> records
# mode `superseded`. Stops at the first blank line so prose below cannot spoof.
body_superseded_by() {  # <decoded-body>
  local target
  target=$(printf '%s\n' "$1" | LC_ALL=C awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ {
      seen++
      if (seen > 1) exit
      in_block = 1
      next
    }
    in_block && /^$/ { exit }
    in_block && /^Resolution mode: / { mode = substr($0, 18); next }
    in_block && /^Superseded by: / { target = substr($0, 16); next }
    END {
      if (mode == "superseded" && target != "") print target
    }
  ')
  case "$target" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s' "$target"
}

# The target task id when the newest resolution block records mode `superseded`.
recorded_superseded_by() {  # <shown-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  body_superseded_by "$body"
}

superseded_block() {  # <target-id> <task-id>
  printf 'Resolution recorded by fm-captain-hold.\nResolution mode: superseded\nSuperseded by: %s\nReconciled by: %s\n' \
    "$1" "$RESOLUTION_BY"
  held_question_lines "$2"
  printf '\nReconciliation evidence:\nReplaced by the captain question on task %s.\n' "$1"
}

# Walk a `Superseded by:` chain for `verify` or `supersede`.
# In `supersede` mode, sets RESOLVED_TARGET_ID on the first hop and also
# accepts an open captain-held target. In `verify` mode, the chain must end in
# a row whose newest resolution is a recorded captain answer (closed, or open
# and no longer captain-held, such as after `answer --release`). Missing,
# unanswered, origin-mismatched, and circular targets refuse in both modes.
RESOLVED_TARGET_ID=
RESOLVED_TARGET_TITLE=
walk_supersede_chain() {  # <verify|supersede> <id> <backend-id> <target> [source-origin]
  local mode=$1 id=$2 backend_id=$3 target=$4 expected_origin=${5:-} expected_origin_id=''
  local cur=$4 visited first=1 cur_show cur_id cur_state cur_hold_kind cur_body cur_decoded
  local cur_origin cur_origin_id next archived_status
  [ "$mode" != supersede ] || { RESOLVED_TARGET_ID=; RESOLVED_TARGET_TITLE=; }
  if [ -n "$expected_origin" ]; then
    expected_origin_id=$(task_identity "$expected_origin") || exit $?
  fi
  visited=",$id,"
  if [ -n "$backend_id" ] && [ "$backend_id" != "$id" ]; then
    visited="${visited}${backend_id},"
  fi
  while [ -n "$cur" ]; do
    case "$visited" in
      *",$cur,"*)
        if [ "$mode" = verify ]; then
          fail "captain-held task $id has a circular supersession pointer involving $cur"
        fi
        fail "superseding $id by $target would create a cycle involving $cur"
        ;;
    esac
    task_show "$cur" || {
      [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $cur"
      task_show_archived "$cur" || {
        archived_status=$?
        [ "$archived_status" -ne 124 ] || exit 124
        if [ "$mode" = verify ]; then
          fail "captain-held task $id is superseded by $cur, which is absent from this home's configured backlog and Done archive (data directory $DATA)"
        fi
        fail "replacement task $cur is absent from this home's configured backlog and Done archive (data directory $DATA)"
      }
    }
    cur_show=$TASK_SHOW_OUTPUT
    cur_id=$(show_field_value "$cur_show" id)
    if [ -n "$cur_id" ] && [ "$cur_id" != "$cur" ]; then
      case "$visited" in
        *",$cur_id,"*)
          if [ "$mode" = verify ]; then
            fail "captain-held task $id has a circular supersession pointer involving $cur_id"
          fi
          fail "superseding $id by $target would create a cycle involving $cur_id"
          ;;
      esac
    fi
    if [ "$mode" = supersede ] && [ "$first" = 1 ]; then
      RESOLVED_TARGET_ID=${cur_id:-$target}
      RESOLVED_TARGET_TITLE=$(show_field_value "$cur_show" title)
      validate_slug replacement-id "$RESOLVED_TARGET_ID"
      first=0
    fi
    cur_state=$(show_field "$cur_show" state)
    cur_hold_kind=$(show_field_value "$cur_show" hold_kind)
    cur_body=$(show_field "$cur_show" body)
    cur_decoded=$(decode_shown_value "$cur_body") \
      || fail "could not decode the body of replacement task $cur"
    cur_origin=$(body_hold_origin "$cur_decoded")
    if [ -n "$cur_origin" ]; then
      cur_origin_id=$(task_identity "$cur_origin") || exit $?
      if [ -n "$expected_origin_id" ]; then
        if [ "$cur_origin_id" != "$expected_origin_id" ]; then
          if [ "$mode" = verify ]; then
            fail "captain-held task $id was held for origin $expected_origin, but replacement $cur was held for origin $cur_origin"
          fi
          fail "replacement task $cur was held for origin $cur_origin, not $expected_origin"
        fi
      else
        expected_origin=$cur_origin
        expected_origin_id=$cur_origin_id
      fi
    fi
    if [ "$cur_state" != "done" ]; then
      if [ "$cur_hold_kind" = captain ]; then
        [ "$mode" = supersede ] && return 0
        fail "captain-held task $id is superseded by $cur, which is still open and held for the captain"
      fi
      if body_newest_resolution_is_answer "$cur_decoded" \
        && [ -z "$(body_hold_set_timestamp "$cur_decoded")" ]; then
        return 0
      fi
      if [ "$mode" = verify ]; then
        fail "captain-held task $id is superseded by $cur, which is still open without a recorded captain answer"
      fi
      fail "replacement task $cur is open and neither held for the captain nor carrying a recorded captain answer"
    fi
    if [ -z "$(body_hold_set_timestamp "$cur_decoded")" ]; then
      next=$(body_superseded_by "$cur_decoded" || true)
      if [ -n "$next" ]; then
        visited="${visited}${cur},"
        if [ -n "$cur_id" ] && [ "$cur_id" != "$cur" ]; then
          visited="${visited}${cur_id},"
        fi
        cur=$next
        continue
      fi
      if body_newest_resolution_is_answer "$cur_decoded"; then
        return 0
      fi
    fi
    if [ "$mode" = verify ]; then
      fail "captain-held task $id is superseded by $cur, which is closed without a recorded captain answer"
    fi
    fail "replacement task $cur is closed without a recorded captain answer"
  done
  if [ "$mode" = verify ]; then
    fail "captain-held task $id has an invalid supersession pointer"
  fi
  fail "replacement task $target is invalid"
}

# Durable state of one captain call: an active captain hold (annotations
# surviving even when a date gate has expired), a recorded captain answer, or a
# closed supersession pointer whose target chain ends in a row carrying a
# recorded captain answer (closed, or open and no longer captain-held). Without
# captain annotations, an open task's leading stamp can signal an incomplete
# re-hold or unfinished release normalization; the old record alone cannot vouch
# for that state. Done tasks retain their recorded resolution as evidence, and
# verify_entry_durable separately checks the stored origin.
verify_hold_durable() {  # <task-id>
  local id=$1 show state hold_kind body decoded backend_id superseded_by source_origin archived_status
  task_show "$id" || {
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $id"
    task_show_archived "$id" || {
      archived_status=$?
      [ "$archived_status" -ne 124 ] || exit 124
      fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
    }
  }
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$state" != "done" ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  superseded_by=$(recorded_superseded_by "$body" || true)
  if [ -n "$superseded_by" ]; then
    if [ "$state" != "done" ]; then
      fail "captain-held task $id carries a supersession pointer to $superseded_by, but it is still open; re-run supersede"
    fi
    backend_id=$(show_field_value "$show" id)
    decoded=$(decode_shown_value "$body") \
      || fail "could not decode the body of captain-held task $id"
    source_origin=$(body_hold_origin "$decoded")
    walk_supersede_chain verify "$id" "$backend_id" "$superseded_by" "$source_origin"
    TASK_SHOW_OUTPUT=$show
    return 0
  fi
  if body_has_resolution_record "$body"; then
    if [ "$state" != "done" ] \
      && [ -n "$(body_hold_set_timestamp "$(decode_shown_value "$body")")" ]; then
      fail "captain-held task $id carries a recorded answer from an earlier call, but its newer hold never completed; re-run the hold or answer it again"
    fi
    return 0
  fi
  fail "captain-held task $id is neither held for the captain nor closed with a recorded captain answer"
}

# --- migrated legacy-id resolution on the Beads backend ---------------------
#
# A home that moved its backlog from markdown to Beads no longer carries the
# legacy hold ids a scout report attested: the migration rehomed every held
# row under a prefixed fm- id and recorded its markdown identity in the row's
# notes as "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>" (fm-hold-migration wrote the dated form on 2026-09-04). When an
# attested legacy id resolves to no task, the beads backend accepts the row the
# migration produced, found by scanning the configured graph's notes for either
# form of that marker line, and only when no row carries the marker by
# prepending the configured prefix to the legacy id - a name-only guess, so it
# is accepted solely for a row still held for the captain and only when it is
# the single such row. A markdown home keeps its legacy rows verbatim, so its
# exact-id resolution is unchanged.

CAPTAIN_MIGRATION_SCAN_LOADED=0
CAPTAIN_MIGRATION_SCAN_JSON=
NL_SEP=$'\n'

# Section-aware extraction from a .tasks.toml: only the named keys inside the
# named section, comments stripped. Prints "<key> <value>" lines.
captain_toml_section_entries() {  # <toml-file> <section> <key-alternation>
  [ -f "$1" ] || return 0
  LC_ALL=C awk -v section="[$2]" -v keys="^($3)[[:space:]]*=" '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { insection = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { insection = (line == section); next }
      if (!insection) next
      if (line ~ keys) {
        key = line
        sub(/[[:space:]]*=.*/, "", key)
        sub(/^[^=]*=[[:space:]]*/, "", line)
        gsub(/^"|"$/, "", line); gsub(/^'\''|'\''$/, "", line)
        printf "%s %s\n", key, line
      }
    }
  ' "$1"
}

captain_beads_toml_entries() {  # <toml-file>
  captain_toml_section_entries "$1" beads 'prefix|path|binary'
}

captain_beads_setting() {  # <entries-output> <setting>
  printf '%s\n' "$1" | sed -n "s/^$2 //p" | head -1
}

# Read the configured beads graph's row listing for a migration-note scan.
# The listing is deliberately re-read per unresolvable key: the cache below
# lives and dies with the command-substitution subshell every resolve_entry
# call site runs in, so it cannot persist across keys - bounded by a scout
# report's handful of attested ids. Returns 0 when the listing loads, and 2
# with the reason on stderr when the graph cannot be read.
captain_migration_scan_load() {  # <resolved-data-dir>
  local data=$1 root entries bd_bin bd_path backend
  [ "$CAPTAIN_MIGRATION_SCAN_LOADED" = 1 ] && return 0
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the configured data directory cannot be resolved for a migration scan: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" != beads ]; then
    CAPTAIN_MIGRATION_SCAN_LOADED=1
    return 0
  fi
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  bd_bin=$(captain_beads_setting "$entries" binary)
  bd_path=$(captain_beads_setting "$entries" path)
  bd_bin=${bd_bin:-bd}
  if [ -z "$bd_path" ]; then
    printf 'fm-captain-hold: the beads backend carries no graph path in %s, so a migrated hold cannot be found\n' "$root/.tasks.toml" >&2
    return 2
  fi
  # A relative [beads] path resolves against the backlog root, the same rule
  # every other .tasks.toml path consumer uses, never against the process CWD.
  case "$bd_path" in
    /*) ;;
    *) bd_path="$root/$bd_path" ;;
  esac
  command -v "$bd_bin" >/dev/null 2>&1 || {
    printf 'fm-captain-hold: the beads binary %s is not on PATH, so a migrated hold cannot be found\n' "$bd_bin" >&2
    return 2
  }
  command -v jq >/dev/null 2>&1 || {
    printf 'fm-captain-hold: jq is required to scan the beads graph for a migrated hold\n' >&2
    return 2
  }
  local bd_err
  bd_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-bd.XXXXXX") || {
    printf 'fm-captain-hold: cannot stage the beads graph read diagnostics\n' >&2
    return 2
  }
  if ! CAPTAIN_MIGRATION_SCAN_JSON=$(BEADS_DIR="$bd_path" "$bd_bin" list --all --json 2>"$bd_err"); then
    printf 'fm-captain-hold: reading the beads graph at %s failed (%s), so a migrated hold cannot be found\n' \
      "$bd_path" "$(sanitize_field "$(head -c 200 "$bd_err" | tr '\n' ' ')")" >&2
    rm -f "$bd_err"
    return 2
  fi
  rm -f "$bd_err"
  CAPTAIN_MIGRATION_SCAN_LOADED=1
  return 0
}

# Resolve one attested legacy id to the migrated row that carries it on the
# beads backend. Prints "<row id> <how>" and returns 0 when exactly one
# migration matches, returns 1 when none does, and returns 2 with the reason on
# stderr when the scan itself cannot run or is ambiguous. The marker note is the
# authoritative evidence and is scanned first; the bare configured prefix is a
# guess, so it only runs when no marker line matches any identity and it accepts
# a row solely when that row is itself still held for the captain.
resolve_migrated_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2 data root entries prefix derived show backend
  local candidate candidate_matches prefixed matches count prefixed_matches prefixed_count
  data=$(fm_backlog_data_absolute "$DATA") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  [ "$backend" = beads ] || return 1
  # Every identity this entry could have been migrated under: the raw entry,
  # and - for a pre-collapse channel key - the derived legacy identity its
  # origin would have minted, because fm-hold-migration recorded the DERIVED
  # id in each migrated row's marker note.
  CAPTAIN_MIGRATION_IDENTITIES=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    derived=$(legacy_hold_id "$origin" "$entry")
    if [ "$derived" != "$entry" ]; then
      CAPTAIN_MIGRATION_IDENTITIES="$CAPTAIN_MIGRATION_IDENTITIES $derived"
    fi
  fi
  captain_migration_scan_load "$data" || return 2
  matches=
  if [ -n "$CAPTAIN_MIGRATION_SCAN_JSON" ]; then
    for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
      candidate_matches=$(printf '%s\n' "$CAPTAIN_MIGRATION_SCAN_JSON" | jq -r \
        --arg exact "migrated from data/backlog.md id $candidate" \
        --arg dated "migrated from data/backlog.md id $candidate on " \
        '.[] | select(((.notes // "") | split("\n")) | any(. == $exact or startswith($dated))) | .id' 2>/dev/null) || {
        printf 'fm-captain-hold: the beads graph scan for the migrated hold of %s could not be parsed\n' "$candidate" >&2
        return 2
      }
      matches="${matches}${matches:+$NL_SEP}${candidate_matches}"
    done
    count=$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l | tr -d ' ')
    case "$count" in
      0) : ;;
      1) printf '%s migrated-note' "$(printf '%s\n' "$matches" | sed '/^$/d' | sed -n 1p)"; return 0 ;;
      *)
        printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s rows carry its marker line (identities tried: %s)\n' \
          "$entry" "$count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
        return 2
        ;;
    esac
  fi
  # No marker line anywhere: a mechanical migration keeps the legacy id under
  # the configured prefix, but that name alone is evidence of nothing, so only
  # a row still held for the captain - and only one of them - is accepted.
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  prefix=$(captain_beads_setting "$entries" prefix)
  [ -n "$prefix" ] || return 1
  prefixed_matches=
  for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
    case "$prefix" in
      *-) prefixed="$prefix$candidate" ;;
      *) prefixed="$prefix-$candidate" ;;
    esac
    # Same shell rule as task_show_or_fail: the row is read out of
    # TASK_SHOW_OUTPUT, so the read cannot sit inside a command substitution.
    task_show "$prefixed" 2>/dev/null || {
      [ "$?" -ne 124 ] || return 124
      continue
    }
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
    prefixed_matches="${prefixed_matches}${prefixed_matches:+$NL_SEP}$prefixed"
  done
  prefixed_count=$(printf '%s\n' "$prefixed_matches" | sed '/^$/d' | wc -l | tr -d ' ')
  case "$prefixed_count" in
    0) return 1 ;;
    1) printf '%s migrated-prefix' "$prefixed_matches"; return 0 ;;
  esac
  printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s captain-held rows carry the configured prefix (identities tried: %s)\n' \
    "$entry" "$prefixed_count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
  return 2
}

# Resolve one inventory entry or channel key to the task that carries it: the
# exact task id when it exists, else the legacy derived identity, else - on the
# beads backend - the migrated row the markdown-to-beads hold migration wrote.
# Prints "<resolved id> <how>", where <how> is exact, legacy, migrated-note or
# migrated-prefix, so a caller can record which evidence carried the attestation.
resolve_entry() {  # <origin-or-empty> <entry>; prints "<id> <how>" or fails
  local origin=$1 entry=$2 legacy migrated rc
  if task_show "$entry"; then
    printf '%s exact' "$entry"
    return 0
  fi
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    if task_show "$legacy"; then
      printf '%s legacy' "$legacy"
      return 0
    fi
  fi
  rc=0
  migrated=$(resolve_migrated_entry "$origin" "$entry") || rc=$?
  case "$rc" in
    0) printf '%s' "$migrated"; return 0 ;;
    2) return 2 ;;
    124) return 124 ;;
  esac
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA); the nearest legacy identity $legacy also resolves to nothing"
  fi
  fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA)"
}

body_hold_set_timestamp() {  # <decoded-task-body>
  printf '%s\n' "$1" \
    | sed -n \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/\1/p' \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/\1/p' \
    | head -1
}

write_hold_set_stamp() {  # <task-id> <shown-body> <timestamp> <preserve-existing-0-or-1>
  local id=$1 body=$2 hold_set=$3 preserve=$4 existing new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  existing=$(body_hold_set_timestamp "$body")
  if [ "$preserve" = 1 ] && [ -n "$existing" ]; then
    return 0
  fi
  if [ -n "$existing" ]; then
    body=${body#"Captain hold set: $existing"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
  fi
  new_body=$(printf 'Captain hold set: %s' "$hold_set")
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-stamp.XXXXXX") \
    || fail "cannot stage the hold-set stamp"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold-set stamp for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold-set stamp on $id"
  fi
  rm -f -- "$tmp"
}

# The origin a hold was recorded for lives in the held task's own body, on a
# line of its own, so `complete` can tell a call held for this origin from one
# held for another. Omitting --origin leaves any existing association intact.
body_hold_origin() {  # <decoded-task-body>
  printf '%s\n' "$1" | sed -n 's/^Captain hold origin: \(.*\)$/\1/p' | head -1
}

task_identity() {
  local id=$1
  if task_show "$id"; then
    id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
    validate_slug backend-task-id "$id"
  elif ! printf '%s\n' "$TASK_SHOW_OUTPUT" | grep -q '^code: NOT_FOUND$'; then
    fail "could not resolve the backend identity of $id"
  fi
  printf '%s' "$id"
}

write_hold_origin() {  # <task-id> <shown-body> <origin>
  local id=$1 body=$2 origin=$3 stamp rest new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  stamp=$(printf '%s\n' "$body" | sed -n 1p)
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before its origin was recorded"
  rest=$(printf '%s\n' "$body" | sed 1d | awk '!/^Captain hold origin: /' \
    | awk 'NF || started { started = 1; print }')
  new_body=$(printf '%s\nCaptain hold origin: %s' "$stamp" "$origin")
  if [ -n "$rest" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-origin.XXXXXX") \
    || fail "cannot stage the hold origin"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold origin for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    printf 'fm-captain-hold: could not record the hold origin on %s\n' "$id" >&2
    return 1
  fi
  rm -f -- "$tmp"
}

# Put back the text a task had before a hold that did not go through.
restore_hold_body() {  # <task-id> <shown-original-body>
  local id=$1 body
  body=$(decode_shown_value "$2") || return 1
  fm_backlog_restore_body "$DATA" "$id" "$body" && return 0
  printf 'fm-captain-hold: could not restore the body of %s after an incomplete hold\n' "$id" >&2
  return 1
}

# The line of the question on <task-id> that waits for the Plan, if any, and
# whether the Plan has refused that line since.
waiting_question_line() {  # <task-id>
  [ ! -s "$STATE/plan-waiting.jsonl" ] || jq -Rcn --arg id "$1" '[inputs | fromjson? | objects
    | select(.kind == "question" and (.key | type) == "string" and (.key | split(":")[2]) == $id)] | last // empty
    | {key, at}' "$STATE/plan-waiting.jsonl" 2>/dev/null
}

waiting_line_refused() {  # <line-or-empty>
  [ -n "$1" ] && jq -Rn --argjson line "$1" -e 'any(inputs | fromjson? | objects;
    .outcome == "refused" and .kind == "question" and .key == $line.key and .at == $line.at)' \
    "$STATE/plan-waiting.log.jsonl" >/dev/null 2>&1
}

refuse_self_inventory() {
  local origin=$1 entry=$2 meta="$STATE/$1.meta"
  if list_has_key "$(meta_value "$meta" decision_keys)" "$entry"; then
    fail "origin $origin cannot be its own captain-call inventory entry; historical decision_keys in $meta still contains $entry; hold a separate captain task with --origin $origin, replace only $entry in the final decision_keys= line with that task id while preserving all other entries, then re-run complete $origin <task-id>"
  fi
  fail "origin $origin cannot be its own captain-call inventory entry; hold a separate captain task for the call and list that task"
}

# --- Done-archive reads on the markdown backend -----------------------------
#
# Done retention moves closed markdown rows into the configured archive, which
# tasks-axi show never reads, so an answered call a scout attested would read as
# absent once retention ran. The completion gate (`complete` and `verify`) reads
# the archive, and `supersede` can also record a `Superseded by:` pointer onto
# an already-archived row; every other mutating path keeps seeing archived rows
# as absent.

# The [markdown] archive key tasks-axi would honour, resolved with tasks-axi's
# own source precedence: the backlog root's .tasks.toml first, then the
# user-level $HOME/.tasks-axi/config.toml. Empty when neither sets it; a relative
# value resolves against the backlog root wherever it was configured, the way
# tasks-axi resolves it.
captain_markdown_archive_setting() {  # <backlog-root>
  local root=$1 archive
  archive=$(captain_toml_section_entries "$root/.tasks.toml" markdown archive | sed -n 's/^archive //p' | head -1)
  if [ -z "$archive" ] && [ -n "${HOME:-}" ]; then
    archive=$(captain_toml_section_entries "$HOME/.tasks-axi/config.toml" markdown archive | sed -n 's/^archive //p' | head -1)
  fi
  printf '%s\n' "$archive"
}

# The archive tasks-axi writes: the [markdown] archive key resolved against the
# backlog root, else done-archive.md beside the addressed backlog file. Returns
# 1 when the configured backend keeps no markdown archive.
captain_markdown_archive_path() {
  local data root backend archive file
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  backend=$(fm_tasks_axi_backend "$root" 2>/dev/null) || return 1
  [ "$backend" = markdown ] || return 1
  archive=$(captain_markdown_archive_setting "$root")
  case "$archive" in
    '')
      file=$(fm_backlog_file "$data") || return 1
      archive="${file%/*}/done-archive.md"
      ;;
    /*) ;;
    *) archive="$root/$archive" ;;
  esac
  printf '%s\n' "$archive"
}

# Read an archived row into TASK_SHOW_OUTPUT exactly as tasks-axi shows a live
# one, by replaying its newest archived block under a scratch Done section. A
# reused id can be archived more than once, and retention appends, so the last
# block is the newest. Returns 1 when the row is not archived.
task_show_archived() {  # <id>; sets TASK_SHOW_OUTPUT
  local id=$1 archive dir status=0 secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10}
  TASK_SHOW_OUTPUT=
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10
  archive=$(captain_markdown_archive_path) || return 1
  [ -f "$archive" ] || return 1
  dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-captain-hold-archive.XXXXXX") \
    || fail "cannot stage the Done archive read for $id"
  printf 'backend = "markdown"\n' > "$dir/.tasks.toml"
  {
    printf '## Done\n'
    LC_ALL=C awk -v id="$id" '
      /^- \[.\] / {
        rest = substr($0, 7)
        inrow = (rest == id || index(rest, id " ") == 1)
        if (inrow) block = $0 "\n"
        next
      }
      inrow && ($0 == "" || $0 ~ /^[[:space:]]/) { block = block $0 "\n"; next }
      { inrow = 0 }
      END { printf "%s", block }
    ' "$archive"
  } > "$dir/backlog.md" || status=1
  if [ "$status" -eq 0 ]; then
    # The replayed archive read gets the same bound as a live backlog read, so a
    # wedged tasks-axi cannot hang verify, or complete while it holds the origin
    # metadata lock. A bound hit is not absence, so it stops loudly with 124.
    # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
    TASK_SHOW_OUTPUT=$(fm_run_timed "$secs" bash -c \
      'cd "$1" 2>/dev/null || exit 1; shift; exec tasks-axi show "$@"' \
      _ "$dir" "$id" --full --file "$dir/backlog.md" 2>/dev/null)
    status=$?
    if [ "$status" -eq 124 ]; then
      printf 'fm-captain-hold: tasks-axi show %s exceeded its %ss Done-archive read bound\n' "$id" "$secs" >&2
    elif [ "$status" -ne 0 ]; then
      status=1
    fi
  fi
  rm -f -- "$dir/backlog.md" "$dir/.tasks.toml"
  rmdir -- "$dir" 2>/dev/null || true
  return "$status"
}

# Serialize markdown Done-archive rewrites with tasks-axi's `<backlog>.lock`
# file lock (`O_CREAT|O_EXCL`) so a concurrent prune or close cannot append
# between read and rename and be lost.
acquire_backlog_archive_lock() {  # <backlog-file> <timeout-secs>
  local lock="${1}.lock" secs=$2 deadline
  deadline=$((SECONDS + secs))
  while ! ( set -C; printf '%s\n' "$$" > "$lock" ) 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "could not acquire backlog lock $lock within ${secs}s"
    fi
    sleep 0.1
  done
  CAPTAIN_ARCHIVE_LOCK=$lock
  CAPTAIN_ARCHIVE_LOCK_HELD=1
}

release_backlog_archive_lock() {
  [ "$CAPTAIN_ARCHIVE_LOCK_HELD" = 1 ] || return 0
  rm -f -- "$CAPTAIN_ARCHIVE_LOCK"
  CAPTAIN_ARCHIVE_LOCK_HELD=0
  CAPTAIN_ARCHIVE_LOCK=
}

# Record a `Superseded by:` block on the newest archived block for <id> in the
# markdown Done archive, formatting the row through tasks-axi update on a
# scratch backlog and atomically splicing only that block back in place under
# tasks-axi's `<backlog>.lock` while preserving the archive's original mode.
write_archived_superseded_record() {  # <task-id> <target-id> <shown-body>
  local id=$1 target=$2 body=$3 abs_data backlog_file archive archive_dir range start end hold_set new_body dir tmp_archive status=0
  local secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10}
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10
  abs_data=$(fm_backlog_data_absolute "$DATA") \
    || fail "data directory cannot be resolved: $DATA"
  backlog_file=$(fm_backlog_file "$abs_data") \
    || fail "${FM_BACKLOG_TRANSITION_ERROR:-cannot resolve the backlog path for $id}"
  archive=$(captain_markdown_archive_path) \
    || fail "cannot resolve the Done archive path for $id"
  body=$(decode_shown_value "$body") \
    || fail "could not decode the archived body for $id"
  hold_set=$(body_hold_set_timestamp "$body")
  if [ -n "$hold_set" ]; then
    body=${body#"Captain hold set: $hold_set"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
  fi
  new_body=$(superseded_block "$target" "$id")
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  acquire_backlog_archive_lock "$backlog_file" "$secs"
  [ -f "$archive" ] && [ ! -L "$archive" ] \
    || fail "Done archive is absent or unsafe: $archive"
  archive_dir=${archive%/*}
  [ -d "$archive_dir" ] && [ ! -L "$archive_dir" ] \
    || fail "Done archive directory is unsafe: $archive_dir"
  range=$(LC_ALL=C awk -v id="$id" '
    /^- \[.\] / {
      rest = substr($0, 7)
      inrow = (rest == id || index(rest, id " ") == 1)
      if (inrow) { start = NR; end = NR }
      next
    }
    inrow && ($0 == "" || $0 ~ /^[[:space:]]/) {
      if ($0 != "") end = NR
      next
    }
    { inrow = 0 }
    END { if (start > 0) printf "%d %d\n", start, end }
  ' "$archive")
  [ -n "$range" ] || fail "archived task $id disappeared from $archive"
  start=${range%% *}
  end=${range##* }
  dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-captain-hold-archive-edit.XXXXXX") \
    || fail "cannot stage the Done archive update for $id"
  printf 'backend = "markdown"\n' > "$dir/.tasks.toml"
  {
    printf '## Done\n'
    LC_ALL=C awk -v s="$start" -v e="$end" 'NR >= s && NR <= e { print }' "$archive"
  } > "$dir/backlog.md" || status=1
  if [ "$status" -eq 0 ] && ! printf '%s\n' "$new_body" > "$dir/body.txt"; then
    status=1
  fi
  if [ "$status" -eq 0 ]; then
    # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
    fm_run_timed "$secs" bash -c \
      'cd "$1" 2>/dev/null || exit 1; shift; exec tasks-axi update "$@"' \
      _ "$dir" "$id" --body-file "$dir/body.txt" --file "$dir/backlog.md" >/dev/null 2>&1 || status=$?
  fi
  if [ "$status" -eq 124 ]; then
    rm -rf -- "$dir"
    fail "tasks-axi update $id exceeded its ${secs}s Done-archive update bound"
  fi
  if [ "$status" -ne 0 ]; then
    rm -rf -- "$dir"
    fail "could not format the archived supersession record for $id"
  fi
  LC_ALL=C awk '
    NR == 1 && $0 == "## Done" { next }
    { lines[++n] = $0 }
    END {
      while (n > 0 && lines[n] == "") n--
      for (i = 1; i <= n; i++) print lines[i]
    }
  ' "$dir/backlog.md" > "$dir/updated-block.md" || {
    rm -rf -- "$dir"
    fail "could not stage the updated archived block for $id"
  }
  [ -s "$dir/updated-block.md" ] || {
    rm -rf -- "$dir"
    fail "archived supersession update for $id produced an empty block"
  }
  tmp_archive=$(umask 077; mktemp "$archive_dir/.done-archive.XXXXXX") || {
    rm -rf -- "$dir"
    fail "cannot stage the updated Done archive for $id"
  }
  if ! LC_ALL=C awk -v start="$start" -v end="$end" -v repl="$dir/updated-block.md" '
    NR < start { print; next }
    NR == start {
      while ((getline line < repl) > 0) print line
      close(repl)
      next
    }
    NR > end { print }
  ' "$archive" > "$tmp_archive" \
    || ! perl -e 'my @st = stat($ARGV[0]) or exit 1; chmod($st[2] & 07777, $ARGV[1]) or exit 1' "$archive" "$tmp_archive" \
    || ! mv -f -- "$tmp_archive" "$archive"; then
    rm -f -- "$tmp_archive"
    rm -rf -- "$dir"
    fail "could not write the updated Done archive for $id"
  fi
  release_backlog_archive_lock
  rm -rf -- "$dir"
}

# The archived row an entry names, under its exact id or its legacy identity.
# A read that hit its bound is not absence: it returns 124 so the caller stops
# loudly instead of reading the row as unarchived.
archived_entry() {  # <origin-or-empty> <entry>; prints the archived id
  local origin=$1 entry=$2 legacy status=0
  task_show_archived "$entry" || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s' "$entry"
    return 0
  fi
  [ "$status" -ne 124 ] || return 124
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    status=0
    task_show_archived "$legacy" || status=$?
    if [ "$status" -eq 0 ]; then
      printf '%s' "$legacy"
      return 0
    fi
    [ "$status" -ne 124 ] || return 124
  fi
  return 1
}

# Resolve one entry and verify the row it names is durably captain-held. A
# resolution failure that is not the read bound keeps resolve_entry's own
# status - its stderr already named the entry; 124 means the backend never
# answered, which is not the same as an unknown entry and must not be spent
# as absence. The result carries the attestation evidence and whether an
# origin was recorded, so completion can disclose the legacy fallback.
verify_entry_durable() {  # <origin-or-empty> <entry>; prints "<id> <how> <origin-state>"
  local origin=$1 entry=$2 resolved resolve_status=0 id how stored origin_state=unrecorded origin_id stored_id resolve_err archived archived_status
  # The origin task is never its own captain-call inventory: it is the work the
  # calls were found in, so accepting it would let a refused hold look recorded.
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ] && [ "$entry" = "$origin" ]; then
    refuse_self_inventory "$origin" "$entry"
  fi
  resolve_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-resolve.XXXXXX") \
    || fail "cannot stage the resolution diagnostics for $entry"
  resolved=$(resolve_entry "$origin" "$entry" 2>"$resolve_err") || resolve_status=$?
  if [ "$resolve_status" -eq 1 ]; then
    archived_status=0
    archived=$(archived_entry "$origin" "$entry") || archived_status=$?
    if [ "$archived_status" -eq 0 ]; then
      resolved="$archived archived"
      resolve_status=0
    elif [ "$archived_status" -eq 124 ]; then
      rm -f -- "$resolve_err"
      exit 124
    else
      cat "$resolve_err" >&2
    fi
  else
    cat "$resolve_err" >&2
  fi
  rm -f -- "$resolve_err"
  if [ "$resolve_status" -ne 0 ]; then
    [ "$resolve_status" -ne 124 ] \
      || fail "the backlog backend exceeded its read bound resolving $entry"
    exit "$resolve_status"
  fi
  id=${resolved%% *}
  how=${resolved##* }
  verify_hold_durable "$id"
  id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
  validate_slug backend-task-id "$id"
  stored=$(body_hold_origin "$(decode_shown_value "$(show_field "$TASK_SHOW_OUTPUT" body)")")
  origin_id=$origin
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    origin_id=$(task_identity "$origin") || exit $?
    [ "$id" != "$origin_id" ] || refuse_self_inventory "$origin" "$entry"
  fi
  if [ -n "$stored" ]; then
    if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
      stored_id=$(task_identity "$stored") || exit $?
      if [ "$stored_id" != "$origin_id" ]; then
        fail "captain-held task $id was held for origin $stored, not $origin; hold a task for $origin or list the right one"
      fi
    fi
    origin_state=recorded
  fi
  printf '%s %s %s\n' "$id" "$how" "$origin_state"
}

# Extract candidate local path tokens from <text>, skipping http(s) URLs and
# non-file URI schemes. Shared by picture and data/-path checks.
extract_path_tokens() {  # <text>
  printf '%s\n' "$1" | sed -E 's#[Hh][Tt][Tt][Pp][Ss]?://[^[:space:]"<>`]*# #g' \
    | tr '[:space:]"`<>()[]|,;' '\n' | tr -d "'" | awk '
    { word = $0; sub(/^[*]+/, "", word); sub(/[.:!?*]+$/, "", word); low = tolower(word) }
    word == "" { next }
    low ~ /^[a-z][a-z0-9+.-]*:\/\// && low !~ /^file:/ { next }
    { sub(/^[^\/~.]*=/, "", word); if (word != "" && !seen[word]++) print word }'
}

# Print each local picture named in <text>, one per line: a bare file name, a
# path, or a file: URL that ends in a picture extension. A picture on the web is
# not local.
local_pictures() {  # <text>
  extract_path_tokens "$1" | awk '
    tolower($0) ~ /[^\/]\.(png|jpe?g|gif|webp|svg|bmp|avif|heic|tiff?)$/ { print }'
}

# Shared readiness check for `ready` and new Quarterdeck holds: an action needs
# neither options nor a recommendation; a decision needs at least two --option
# values and a --recommend value. Prints what is missing, or empty when ready.
hold_shape_missing() {  # <needs> <options-json> <recommend>
  local needs=$1 options=$2 recommend=$3 missing=''
  [ "$needs" != action ] || return 0
  jq -e 'length >= 2' <<<"${options:-[]}" >/dev/null 2>&1 || missing='at least two --option values'
  [ -n "$recommend" ] || missing="${missing:+$missing and }a --recommend value"
  printf '%s' "$missing"
}

# The same check for an action that is about to be put to the captain: it says
# what becomes of its follow-up work, or the captain cannot tell a look from a yes.
# The reason's wording is never searched for jobs.
follow_ups_missing() {  # <needs> <options-json> <goes-ahead-json>
  [ "$1" = action ] && [ -z "$3" ] && ! jq -e 'length > 0' <<<"${2:-[]}" >/dev/null 2>&1 || return 0
  printf '%s' "a word on its follow-up jobs: --goes-ahead '<job>' for each one that goes ahead without the captain's yes, --option '<do the job> => <consequence>' for a yes as a button, or --no-follow-ups when there are none"
}

hold_guidance_example() {  # <task-id>
  printf "Put the question itself in --reason, attach any local file with --document '<type>:<label>=<path>', and when there are several questions run hold once per question with its own task id, options, and recommendation, giving every question of one topic the same --origin so they share one card. Example: bin/fm-captain-hold.sh hold %s --title '<title>' --reason '<question>' --option '<choice> => <consequence>' --option '<choice> => <consequence>' --recommend '<choice>' --origin <origin-id>" "$1"
}

# Refuse a new captain hold under Quarterdeck when it does not declare what it
# asks or fails the shared `ready` check (decisions need >= 2 options and a
# recommendation; an action says what becomes of its follow-up work).
refuse_new_hold_shape() {  # <task-id> <needs> <options-given> <options-json> <recommend> <goes-ahead-json>
  local id=$1 needs=$2 options_given=$3 options_json=$4 recommend=$5 goes_ahead_json=$6 missing
  if [ -z "$needs" ] && [ "$options_given" = 0 ]; then
    fail "new captain hold on $id must declare what it asks (--needs decision|action: --needs action with a word on its follow-up jobs, or a decision with at least two --option values and a --recommend value); to pause work that asks nothing of the captain, use: fm-captain-hold.sh pause $id --reason ... --until YYYY-MM-DD. $(hold_guidance_example "$id")"
  fi
  missing=$(hold_shape_missing "$needs" "$options_json" "$recommend")$(follow_ups_missing "$needs" "$options_json" "$goes_ahead_json")
  [ -z "$missing" ] || fail "new captain hold on $id needs $missing. $(hold_guidance_example "$id")"
}

# Print each existing local file or folder under this home's data/ named in
# <text> that no --document attaches, one "<kind>\t<path>\t<word as written>" a
# line. Tests existence on disk; never judges prose.
unattached_data_paths() {  # <text> <documents-json-or-empty>
  local text=$1 docs_json=$2 data_abs attached tok clean cand dir real
  [ -n "$text" ] || return 0
  data_abs=$(CDPATH='' cd -- "$DATA" 2>/dev/null && pwd -P) || return 0
  attached=$(jq -r '.[] | split("=")[1:] | join("=") | sub("^[Ff][Ii][Ll][Ee]://(localhost)?"; "")' <<<"${docs_json:-[]}" 2>/dev/null || true)
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    clean=$(printf '%s' "$tok" | sed -E 's#^[Ff][Ii][Ll][Ee]://(localhost)?##')
    case "$clean" in */*) ;; *) continue ;; esac
    case "$clean" in
      /*) cand=$clean ;;
      ./data/*) cand="$data_abs/${clean#./data/}" ;;
      data/*) cand="$data_abs/${clean#data/}" ;;
      *) cand="$data_abs/$clean" ;;
    esac
    [ "$cand" = / ] || cand=${cand%/}
    [ -e "$cand" ] || continue
    if [ -d "$cand" ]; then
      real=$(CDPATH='' cd -- "$cand" 2>/dev/null && pwd -P) || continue
      case "$real/" in "$data_abs"/*) ;; *) continue ;; esac
      printf 'folder\t%s\t%s\n' "$real" "$tok"
    elif [ -f "$cand" ]; then
      dir=$(CDPATH='' cd -- "$(dirname -- "$cand")" 2>/dev/null && pwd -P) || continue
      real="$dir/$(basename -- "$cand")"
      case "$real" in "$data_abs"/*) ;; *) continue ;; esac
      case $'\n'"$attached"$'\n' in *$'\n'"$real"$'\n'*) continue ;; esac
      printf 'file\t%s\t%s\n' "$real" "$tok"
    fi
  done < <(extract_path_tokens "$text")
}

# Refuse any such path named in <text>. Folders can never be attached and are
# always refused.
refuse_unattached_data_paths() {  # <task-id> <text> <documents-json-or-empty> <kept-documents-json-or-empty>
  local id=$1 kind real tok folders='' files='' seen_real=''
  while IFS=$'\t' read -r kind real tok; do
    case $'\n'"$seen_real"$'\n' in *$'\n'"$real"$'\n'*) continue ;; esac
    seen_real="${seen_real:+$seen_real$'\n'}$real"
    case "$kind" in
      folder) folders="${folders:+$folders, }$tok" ;;
      file) files="${files:+$files, }$tok" ;;
    esac
  done < <(unattached_data_paths "$2" "${3:-$4}")
  if [ -n "$folders" ] || [ -n "$files" ]; then
    local detail=''
    [ -z "$folders" ] || detail="folders cannot be attached: $folders"
    [ -z "$files" ] || detail="${detail:+$detail; }unattached local files under data/: $files"
    fail "the hold names local paths under data/ that the captain cannot open ($detail). $(hold_guidance_example "$id")"
  fi
}

# Copy stdin, replacing each word a new hold would refuse for want of a
# document, so words nobody can attach to never keep a question from being held.
command_mask() {
  local text words
  text=$(cat)
  words=$(local_pictures "$text"; unattached_data_paths "$text" '' | cut -f3)
  printf '%s\n' "$text" | jq -Rsr --arg words "$words" '
    ($words | split("\n") | map(select(. != "")) | unique | sort_by(-length)
      | map(gsub("(?<c>[.^$*+?()\\[\\]{}|\\\\])"; "\\" + .c))) as $w
    | rtrimstr("\n")
    | if $w == [] then . else
        gsub("(?<![^[:space:]\"\u0027`<>()\\[\\]|,;*=])(" + ($w | join("|")) + ")(?=[.:!?*]*([[:space:]\"\u0027`<>()\\[\\]|,;]|$))"; "(local file)")
      end'
}

shell_word() {  # <text>
  case "$1" in
    ''|*[!A-Za-z0-9_./:=-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Print each picture that no attached image document shows, one JSON object a
# line: {picture, name, tag}, with a file name and a label to attach it under
# that no other named picture shares.
unmatched_pictures() {  # <pictures> <documents-json-or-empty>
  jq -cn --arg pictures "$1" --argjson documents "${2:-[]}" '
    def base: split("/") | last;
    def stem: sub("[.][^.]*$"; "");
    def clean: sub("^[Ff][Ii][Ll][Ee]://(localhost)?"; "");
    def shared(f): group_by(f) | map(select(length > 1)[]);
    [$documents[] | select(startswith("image:")) | .[6:]
      | {tag: (split("=")[0] | ascii_downcase), source: (split("=")[1:] | join("=") | clean)}] as $images
    | [$pictures | split("\n")[] | select(. != "") | {picture: ., path: clean}] | unique_by(.path)
    # A bare name beside a longer path to the same file is that file.
    | . as $all | map(select(.path as $p | any($all[]; .path | endswith("/" + $p)) | not))
    | (shared(.path | base | ascii_downcase) | map(.path)) as $clash
    | map(.path as $p | .name = (if $clash | index($p)
        then [$p | split("/")[] | select(test("^[.~]*$") | not)] | join("-") else $p | base end))
    | (shared(.name | stem | ascii_downcase) | map(.name)) as $clash
    | map(.name as $n | .tag = (if $clash | index($n) then $n else $n | stem end))
    | .[] | . as $want | ([$want.name, $want.tag] | map(ascii_downcase)) as $words
    | select(any($images[]; (.tag as $l | $words | index($l)) or .source == $want.path or (.source | endswith("/" + $want.path))
        or (.source | base | ascii_downcase) == $words[0]) | not)
    | {picture, name, tag}'
}

# Refuse a question that names local pictures no attached document shows,
# printing the same command with a --document for each of them.
refuse_unattached_pictures() {  # <pictures> <documents-json-or-empty> <kept-documents-json-or-empty> <hold args...>
  local missing kept=$3 command='bin/fm-captain-hold.sh hold' word label name names
  [ -n "$1" ] || return 0
  missing=$(unmatched_pictures "$1" "${2:-$3}") || fail "could not compare the named pictures with the attached ones"
  [ -n "$missing" ] || return 0
  shift 3
  for word in "$@"; do command="$command $(shell_word "$word")"; done
  # Passing one document replaces the ones the hold keeps, so repeat those.
  while IFS= read -r word; do
    [ -z "$word" ] || command="$command --document $(shell_word "$word")"
  done < <(jq -r '.[]' <<<"${kept:-[]}")
  while IFS=$'\t' read -r label name; do
    command="$command --document $(shell_word "image:$label=$DATA/$id/$name")"
  done < <(jq -r '[.tag, .name] | join("\t")' <<<"$missing")
  names=$(jq -rs 'map(.picture + (.name as $n | if .picture | endswith($n) then "" else " as " + $n end)) | join(", ")' <<<"$missing")
  fail "the question names pictures it does not attach, and the captain cannot open a file name: $names. Copy each one to $DATA/$id/, then run: $command
If you mean only the name and not the picture, reword the question without the file name."
}

# Refuse to replace a question while the captain's answer to it is unapplied.
refuse_unapplied_answer() {  # <task-id>
  local rc=0
  quarterdeck_enabled || return 0
  # shellcheck disable=SC1091 # Linted on their own; sourced in a subshell so non-Quarterdeck calls skip them.
  ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    fm_quarterdeck_task_answers "$STATE" "$CONFIG" \
      "${FM_QUARTERDECK_CLI_TIMEOUT:-20}" "$1" ) || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) fail "the captain's answer on task $1 is waiting to be applied; nothing was changed. Let the listener apply it first. If the task is no longer held, restore the old question with bin/fm-tasks-axi.sh hold $1 --reason \"<old question>\" --kind captain" ;;
    *) fail "the card status for task $1 could not be read; nothing was changed. Retry when the Quarterdeck command answers" ;;
  esac
}

# 0 when this home publishes cards and its page command cannot group them.
page_cannot_group() {
  quarterdeck_enabled || return 1
  # shellcheck disable=SC1091 # Linted on their own; sourced in a subshell so non-Quarterdeck calls skip them.
  ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    cli=$(fm_quarterdeck_cli "$CONFIG") || exit 0
    help=$(fm_run_timed "${FM_QUARTERDECK_CLI_TIMEOUT:-20}" "$cli" add --help 2>/dev/null) || help=
    ! fm_quarterdeck_help_has_topic "$help" )
}

# Refuse a second open question from <origin>, naming the first.
refuse_same_origin() {  # <origin-identity> <task-id>
  local records other task key=''
  records=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null) \
    || fail "could not read the open captain calls to check for one from $1"
  other=$(jq -c --arg o "$1" --arg id "$2" '[.backlog.records[] | select(.structured == true)
        | select(.hold_kind == "captain" and .state != "done" and .id != $id)
        | select(any(.body_lines[]?; . == "Captain hold origin: " + $o))][0] // empty' <<<"$records") \
    || fail "could not read the open captain calls to check for one from $1"
  [ -n "$other" ] || return 0
  task=$(jq -r .id <<<"$other")
  if quarterdeck_enabled; then
    # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell so non-Quarterdeck calls skip it.
    key=$( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
      home=$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG") && generation=$(fm_quarterdeck_call_generation "$STATE" "$other") \
        && fm_quarterdeck_key "$home" "$task" "$generation") || key=''
  fi
  printf 'fm-captain-hold: already asked: %s%s is an open captain call from the same origin %s. Add to it instead: repeat its hold with the fuller question. Pass --separate-question only for a genuinely different question.\n' \
    "$task" "${key:+ ($key)}" "$1" >&2
  exit 3
}

# Print one --document value with its file as an absolute path, or refuse it.
resolved_document() {  # <type:label=source>
  local value=$1 type label source dir data
  validate_one_line document "$value"
  type=${value%%:*} label=${value#*:}
  source=${label#*=}
  case "$value" in *:*=*) ;; *) fail "--document must be <type>:<label>=<path or URL>: $value" ;; esac
  case "$type" in
    markdown|pdf|image|video|webpage) ;;
    *) fail "--document type must be markdown, pdf, image, video, or webpage: $value" ;;
  esac
  label=${label%%=*}
  ! is_blank "$label" || fail "--document needs a label the captain can read: $value"
  case "$label" in /*|http://*|https://*) fail "--document needs a label before the path: $value" ;; esac
  case "$source" in
    http://*|https://*) ;;
    *)
      [ -f "$source" ] && [ -r "$source" ] || fail "--document names a file that does not exist or cannot be read: $source"
      [ ! -L "$source" ] || fail "--document must name the file itself, not a link to it: $source"
      dir=$(CDPATH='' cd -- "$(dirname -- "$source")" && pwd -P) || fail "cannot resolve $source"
      data=$(CDPATH='' cd -- "$DATA" && pwd -P) || fail "cannot resolve $DATA"
      case "$dir/" in
        "$data"/*) ;;
        *) fail "the page cannot serve a file outside $DATA; copy it to $DATA/$id/ and attach that copy: $source" ;;
      esac
      source="$dir/$(basename -- "$source")" ;;
  esac
  printf '%s:%s=%s\n' "$type" "$label" "$source"
}

# Refuse a long question with no line break (length and line breaks only).
refuse_unformatted_reason() {  # <reason>
  local reason=$1
  case "$reason" in
    *$'\n'*) return 0 ;;
  esac
  [ "${#reason}" -le 300 ] \
    || fail "question is ${#reason} characters with no line break; format long questions as: the question on the first line, a blank line, then two to four short points"
}

command_hold() {
  local id=${1:-} title='' reason='' repo='' origin='' until='' show state existing_title body='' hold_kind hold_set occurrence
  local existing_hold_kind='' existing_held='' preserve_hold_set=0 stored_reason original_body='' hold_status=0
  local existing_stored_reason='' existing_reason='' existing_until='' prior_occ='' replaced_text='' kept_origin=''
  local replied=0 needs='' new_question=0 options_given=0 options_json='' consequences_json='' option recorded recommend=''
  local documents_json='' kept_documents='' document pictures='' all_text='' separate=0 topic='' topic_title='' unrelated=0 check=0 header replaced=''
  local one_card=0 needs_words_json='' goes_ahead_json='' no_follow_ups=0 follow_up missing publish_rc=0 earlier_line=''
  local -a row_mark=()
  local -a options=() documents=() needs_words=() goes_ahead=() asked=("$@")
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      --origin) shift; origin=${1:-} ;;
      --until) shift; until=${1:-} ;;
      --needs) shift; needs=${1:-} ;;
      --option) shift; options+=("${1:-}"); options_given=1 ;;
      --needs-words) shift; needs_words+=("${1:-}") ;;
      --goes-ahead) shift; goes_ahead+=("${1:-}") ;;
      --no-follow-ups) no_follow_ups=1 ;;
      --document) shift; documents+=("${1:-}") ;;
      --recommend)
        shift
        recommend=${1:-}
        validate_one_line recommendation "$recommend"
        ! is_blank "$recommend" || fail "--recommend must not be blank"
        ;;
      --new-question) new_question=1 ;;
      --separate-question) separate=1 ;;
      --topic)
        shift
        topic=${1:-}
        validate_slug topic "$topic"
        [ "$topic" != none ] || fail "--topic cannot be none; pass --unrelated instead"
        ;;
      --topic-title)
        shift
        topic_title=${1:-}
        validate_one_line topic-title "$topic_title"
        ! is_blank "$topic_title" || fail "--topic-title must not be blank"
        ;;
      --unrelated) separate=1; unrelated=1 ;;
      --check) check=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  if [ "$unrelated" = 1 ]; then
    [ -z "$topic" ] && [ -z "$topic_title" ] || fail "--unrelated cannot be combined with --topic or --topic-title"
    topic=none
  fi
  validate_slug task-id "$id"
  ! is_blank "$reason" || fail "reason must not be empty"
  refuse_unformatted_reason "$reason"
  if [ "${#documents[@]}" -gt 0 ]; then
    [ "${#documents[@]}" -le 10 ] || fail "at most 10 --document values are allowed"
    for document in "${documents[@]}"; do
      document=$(resolved_document "$document") || exit 1
      documents_json=$(jq -c --arg d "$document" '. + [$d]' <<<"${documents_json:-[]}") || fail "could not encode the hold documents"
    done
  fi
  all_text=$(printf '%s\n' "$reason" "$recommend" "${options[@]+"${options[@]}"}" "${goes_ahead[@]+"${goes_ahead[@]}"}")
  pictures=$(local_pictures "$all_text")
  case "$needs" in
    ''|decision|action) : ;;
    *) fail "--needs must be decision or action: $needs" ;;
  esac
  if [ "$options_given" = 1 ]; then
    [ "${#options[@]}" -le 10 ] || fail "at most 10 --option values are allowed"
    for option in "${options[@]}"; do
      validate_one_line option "$option"
      ! is_blank "$option" || fail "an --option must not be blank"
      [ "$(printf '%s' "$option" | LC_ALL=C wc -c | tr -d ' ')" -le 200 ] \
        || fail "an --option must be at most 200 bytes: $option"
    done
    options_json=$(jq -cn '$ARGS.positional | map(split(" => ") | .[0] | gsub("^\\s+|\\s+$"; ""))' \
      --args "${options[@]}") || fail "could not encode the hold options"
    consequences_json=$(jq -cn '$ARGS.positional
        | map(if test(" => ") then (split(" => ") | .[1:] | join(" => ") | gsub("^\\s+|\\s+$"; "")) else "" end)
        | if all(. == "") then empty else . end' --args "${options[@]}") \
      || fail "could not encode the hold option consequences"
    jq -e 'all(. != "")' <<<"$options_json" >/dev/null || fail "an --option must name a choice before =>"
  fi
  if [ "${#needs_words[@]}" -gt 0 ]; then
    needs_words_json=$(jq -cn '$ARGS.positional | unique' --args "${needs_words[@]}") || fail "could not encode --needs-words"
    jq -e --argjson o "${options_json:-[]}" 'all(. as $w | $o | index([$w]))' <<<"$needs_words_json" >/dev/null \
      || fail "each --needs-words must name a choice given with --option"
  fi
  if [ "${#goes_ahead[@]}" -gt 0 ] || [ "$no_follow_ups" = 1 ]; then
    [ "$needs" != decision ] || fail "--goes-ahead and --no-follow-ups belong to --needs action"
    [ "${#goes_ahead[@]}" -eq 0 ] || [ "$no_follow_ups" = 0 ] || fail "--goes-ahead cannot be combined with --no-follow-ups"
    [ "${#goes_ahead[@]}" -le 10 ] || fail "at most 10 --goes-ahead values are allowed"
    for follow_up in "${goes_ahead[@]+"${goes_ahead[@]}"}"; do
      validate_one_line goes-ahead "$follow_up"
      ! is_blank "$follow_up" || fail "--goes-ahead must name a job"
      [ "$(printf '%s' "$follow_up" | LC_ALL=C wc -c | tr -d ' ')" -le 200 ] \
        || fail "a --goes-ahead must be at most 200 bytes: $follow_up"
    done
    goes_ahead_json=$(jq -cn '$ARGS.positional' --args "${goes_ahead[@]+"${goes_ahead[@]}"}") || fail "could not encode --goes-ahead"
  fi
  # bin/fm-hold-reason-lib.sh owns the storage constraint and reversible encoding.
  stored_reason=$(fm_hold_reason_encode "$reason") || fail "could not encode the hold reason"
  if [ -n "$origin" ]; then
    validate_slug origin-id "$origin"
  fi
  if [ -n "$until" ]; then
    case "$until" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
  fi
  hold_set=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  case "$hold_set" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
    *) fail "FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp" ;;
  esac
  if [ "$check" = 1 ]; then
    refuse_unattached_pictures "$pictures" "$documents_json" '' "${asked[@]}"
    if quarterdeck_enabled; then
      refuse_new_hold_shape "$id" "$needs" "$options_given" "$options_json" "$recommend" "$goes_ahead_json"
      refuse_unattached_data_paths "$id" "$all_text" "$documents_json" ''
    fi
    return 0
  fi
  if [ -n "$origin" ] && [ "$separate" = 0 ] && page_cannot_group; then
    one_card=1
    acquire_origin_lock
  fi
  acquire_task_control_lock "$id"
  require_tasks_axi
  if [ -n "$origin" ]; then
    origin=$(task_identity "$origin") || exit $?
  fi
  if task_show "$id"; then
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    [ "$state" != "done" ] \
      || fail "task $id is already closed; a new captain call needs its own task"
    existing_hold_kind=$(show_field_value "$show" hold_kind)
    existing_held=$(show_field_value "$show" held)
    # A put-off captain question is still open once its day has come.
    if [ "$existing_held" = yes ] || [ "$existing_hold_kind" = captain ]; then
      existing_stored_reason=$(show_field_value "$show" hold_reason)
      existing_until=$(show_field_value "$show" hold_until)
    fi
    if [ "$existing_hold_kind" = captain ] && [ "$existing_held" = yes ]; then
      preserve_hold_set=1
      existing_reason=$(jq -cn --arg r "$existing_stored_reason" '{records:[{hold_reason:$r}]}' \
        | fm_hold_reason_decode_stream json | jq -r '.records[0].hold_reason') \
        || existing_reason=$existing_stored_reason
      # A repeated hold keeps the words and documents it does not replace.
      header=$(decode_shown_value "$(show_field "$show" body)" \
        | awk '/^Resolution recorded by fm-(captain|decision)-hold[.]$/ { exit } { print }')
      [ -z "$goes_ahead_json" ] || [ -n "$needs" ] || ! grep -qx 'Captain hold needs: decision' <<<"$header" \
        || fail "--goes-ahead and --no-follow-ups belong to --needs action, and $id asks for a decision"
      # New words on an open action are a new card, which says it too.
      if [ "$existing_reason" != "$reason" ] && quarterdeck_enabled; then
        missing=$(follow_ups_missing "${needs:-$(sed -n 's/^Captain hold needs: //p' <<<"$header" | head -1)}" \
          "${options_json:-$(sed -n 's/^Captain hold options: //p' <<<"$header" | head -1)}" \
          "${goes_ahead_json:-$(sed -n 's/^Captain hold goes ahead: //p' <<<"$header" | head -1)}")
        [ -z "$missing" ] || fail "new words on the captain hold $id need $missing"
      fi
      [ -n "$documents_json" ] || kept_documents=$(sed -n 's/^Captain hold documents: //p' <<<"$header" | head -1)
      [ "$options_given" = 1 ] || pictures="$pictures
$(local_pictures "$(sed -nE 's/^Captain hold (options|consequences): //p' <<<"$header")")"
      [ -n "$recommend" ] || pictures="$pictures
$(local_pictures "$(sed -n 's/^Recommendation: //p' <<<"$header")")"
    elif [ "$one_card" = 1 ]; then
      refuse_same_origin "$origin" "$id"
    fi
    refuse_unattached_pictures "$pictures" "$documents_json" "$kept_documents" "${asked[@]}"
    if [ "$existing_hold_kind" != captain ] && [ "$new_question" = 0 ] && quarterdeck_enabled \
      && body_has_resolution_record "$(show_field "$show" body)"; then
      recorded=$(newest_recorded_answer "$(show_field "$show" body)")
      fail "task $id already records a captain resolution (mode $(recorded_resolution_mode "$(show_field "$show" body)" || printf unknown)): ${recorded:-no answer text}; pass --new-question to ask a genuinely new question"
    fi
    if [ "$existing_hold_kind" != captain ] && quarterdeck_enabled; then
      refuse_new_hold_shape "$id" "$needs" "$options_given" "$options_json" "$recommend" "$goes_ahead_json"
      refuse_unattached_data_paths "$id" "$all_text" "$documents_json" ''
    fi
    if [ "$preserve_hold_set" = 0 ] || [ "$existing_reason" != "$reason" ]; then
      refuse_unapplied_answer "$id"
    fi
    if [ -n "$title" ]; then
      existing_title=$(show_field_value "$show" title)
      [ "$existing_title" = "$title" ] || fail "existing task $id has a different title"
    fi
  else
    refuse_unattached_pictures "$pictures" "$documents_json" '' "${asked[@]}"
    [ "$one_card" = 0 ] || refuse_same_origin "$origin" "$id"
    if quarterdeck_enabled; then
      refuse_new_hold_shape "$id" "$needs" "$options_given" "$options_json" "$recommend" "$goes_ahead_json"
      refuse_unattached_data_paths "$id" "$all_text" "$documents_json" ''
    fi
    refuse_unapplied_answer "$id"
    [ -n "$title" ] || fail "--title is required to create task $id"
    validate_one_line title "$title"
    if [ -z "$repo" ] && [ -n "$origin" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    [ -z "$origin" ] || body=$(printf 'Origin: %s' "$origin")
    # tasks-axi add never passes --due. Beads due.required would refuse this
    # create, and captain holds have no due semantics, so waive it for this
    # call only. --kind captain stays metadata; Beads native type is task.
    if [ -n "$body" ]; then
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" >/dev/null \
        || fail "could not create task $id"
    else
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" >/dev/null \
        || fail "could not create task $id"
    fi
    row_mark=(created-row)
  fi
  # Publish the timestamp before the captain-hold annotation. A concurrent
  # snapshot may see the harmless stamp by itself, but can never see a newly
  # held task without the timestamp that defines this hold lifecycle's age.
  task_show_or_fail "$id" "task $id disappeared before recording its hold-set stamp"
  original_body=$(show_field "$show" body)
  prior_occ=$(( $(resolution_record_count "$original_body") + 1 ))
  # Determine whether this hold replaces an open, unanswered Quarterdeck card
  # (either a kept card from an earlier unrecorded unhold, or an open card whose
  # stored question differs by exact equality). Write the reconcile record only
  # AFTER the new hold is verified so a failed hold never leaves a record that
  # would let sync close the old card with nothing replacing it.
  # A question the captain already replied to is neither replaced nor asked
  # again.
  # shellcheck disable=SC1091 # Linted on its own.
  if ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    fm_quarterdeck_replied "$STATE" "$id" "$reason" >/dev/null ); then
    replied=1
  elif [ "$preserve_hold_set" = 0 ]; then
    # shellcheck disable=SC1091 # Linted on its own.
    if ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
      fm_quarterdeck_card_open "$STATE" "$id" "$prior_occ" ); then
      replaced=$prior_occ
      replaced_text="Replaced by a new captain question on this task: $(first_non_empty_line "$reason")"
    fi
  elif [ "$existing_reason" != "$reason" ]; then
    # shellcheck disable=SC1091 # Linted on its own.
    if ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
      fm_quarterdeck_card_open "$STATE" "$id" "$prior_occ" ); then
      replaced=$prior_occ
      replaced_text="Replaced question ($(first_non_empty_line "$existing_reason")) with: $(first_non_empty_line "$reason")"
    fi
  fi
  write_hold_set_stamp "$id" "$original_body" "$hold_set" "$preserve_hold_set"
  task_show_or_fail "$id" "task $id disappeared while recording its hold-set stamp"
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id did not retain its hold-set stamp"
  if [ -n "$until" ]; then
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain --until "$until" >/dev/null \
      || hold_status=$?
  else
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain >/dev/null \
      || hold_status=$?
  fi
  if [ "$hold_status" -ne 0 ]; then
    # Restore the body without resolving its old origin again. The new origin
    # is still unpublished even if this best-effort restoration fails.
    restore_hold_body "$id" "$original_body" || true
    fail "could not hold task $id for the captain"
  fi
  task_show "$id" || fail "task $id disappeared while holding it"
  show=$TASK_SHOW_OUTPUT
  hold_kind=$(show_field_value "$show" hold_kind)
  [ "$hold_kind" = captain ] || fail "task $id did not retain its captain hold"
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id lost its hold-set stamp while being held"
  if [ -n "$replaced" ]; then
    DECISION_TEXT=$replaced_text
    DECISION_DIGEST=$(sha256_text "$DECISION_TEXT")
    RESOLUTION_BY=$(default_supervisor_actor)
    if ! ( write_resolution_record "$id" reconciled "$(show_field "$show" body)" ); then
      if [ "$existing_hold_kind" = captain ]; then
        if [ -n "$existing_until" ]; then
          tasks_axi hold "$id" --reason "$existing_stored_reason" --kind captain --until "$existing_until" >/dev/null 2>&1 || true
        else
          tasks_axi hold "$id" --reason "$existing_stored_reason" --kind captain >/dev/null 2>&1 || true
        fi
        restore_hold_body "$id" "$original_body" || true
        fail "could not record the replaced question on $id; old question kept unchanged"
      fi
      tasks_axi unhold "$id" >/dev/null 2>&1 || true
      restore_hold_body "$id" "$original_body" || true
      fail "could not record the replaced question on $id; old card stays up"
    fi
    task_show_or_fail "$id" "task $id disappeared while recording its replaced question"
    quarterdeck_enabled || publish_parent_hold "$id" "$replaced" resolved reconciled '' "reconciled: $DECISION_TEXT" "$RESOLUTION_BY" "$DECISION_TEXT"
  fi
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  quarterdeck_enabled || publish_parent_hold "$id" "$occurrence" needs-decision "$reason" "$until"
  if [ -n "$origin" ]; then
    write_hold_origin "$id" "$(show_field "$show" body)" "$origin" || exit $?
  elif [ "$preserve_hold_set" = 1 ] && [ -n "$replaced" ]; then
    kept_origin=$(body_hold_origin "$header")
    [ -z "$kept_origin" ] || write_hold_origin "$id" "$(show_field "$show" body)" "$kept_origin" || exit $?
  fi
  release_origin_lock
  task_show_or_fail "$id" "task $id disappeared while recording what it needs"
  if [ "$preserve_hold_set" = 1 ] && [ -n "$replaced" ]; then
    [ -n "$needs" ] || needs=$(sed -n 's/^Captain hold needs: //p' <<<"$header" | head -1)
    [ -n "$documents_json" ] || documents_json=$(sed -n 's/^Captain hold documents: //p' <<<"$header" | head -1)
    [ -n "$topic" ] || topic=$(sed -n 's/^Captain hold topic: //p' <<<"$header" | head -1)
    [ "$topic" = none ] || [ -n "$topic_title" ] || topic_title=$(sed -n 's/^Captain hold topic title: //p' <<<"$header" | head -1)
    [ -n "$needs_words_json" ] || needs_words_json=$(sed -n 's/^Captain hold needs words: //p' <<<"$header" | head -1)
    [ -n "$goes_ahead_json" ] || [ "$needs" = decision ] || goes_ahead_json=$(sed -n 's/^Captain hold goes ahead: //p' <<<"$header" | head -1)
    if [ "$options_given" = 0 ]; then
      options_json=$(sed -n 's/^Captain hold options: //p' <<<"$header" | head -1)
      consequences_json=$(sed -n 's/^Captain hold consequences: //p' <<<"$header" | head -1)
      [ -z "$options_json" ] || options_given=1
    fi
    [ -n "$recommend" ] || recommend=$(sed -n 's/^Recommendation: //p' <<<"$header" | head -1)
  fi
  write_hold_shape "$id" "$(show_field "$show" body)" "$needs" "$options_given" "$options_json" \
    "$consequences_json" "$preserve_hold_set" "$recommend" "$documents_json" "$topic" "$topic_title" "$needs_words_json" "$goes_ahead_json" || exit $?
  if quarterdeck_enabled; then
    publish_rc=0
    earlier_line=$(waiting_question_line "$id")
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-quarterdeck.sh" publish "$id" "${row_mark[@]+"${row_mark[@]}"}" </dev/null >/dev/null \
      || publish_rc=$?
    if [ "$publish_rc" -eq 2 ]; then
      # Quarterdeck explicitly refused the question: undo the backlog change so
      # no hold or newly created row is left behind. fm-quarterdeck.sh already
      # printed the refusal reason to stderr.
      local left='nothing waits for the captain' still='its captain hold is still there'
      if [ "${#row_mark[@]}" -gt 0 ]; then
        if ! tasks_axi rm "$id" >/dev/null 2>&1; then
          if tasks_axi unhold "$id" >/dev/null 2>&1; then
            printf 'actionable: the question was refused but its new task %s could not be removed; it is left unheld in the backlog\n' "$id" >&2
          else
            left=$still
            printf 'actionable: the question was refused but the captain hold on new task %s is STILL THERE; remove the task from the backlog root with: tasks-axi rm %s\n' "$id" "$id" >&2
          fi
        fi
      elif { [ "$existing_held" = yes ] || [ "$existing_hold_kind" = captain ]; } && ! { [ "$existing_hold_kind" = captain ] && waiting_line_refused "$earlier_line"; }; then
        local -a rehold=(hold "$id" --reason "$existing_stored_reason" --kind "$existing_hold_kind")
        [ -z "$existing_until" ] || rehold+=(--until "$existing_until")
        if ! tasks_axi "${rehold[@]}" >/dev/null 2>&1; then
          left=$still
          printf 'actionable: the question was refused but its captain hold on task %s is STILL THERE; put the earlier hold back from the backlog root with: tasks-axi %s\n' "$id" "$(printf '%q ' "${rehold[@]}")" >&2
        elif [ "$existing_hold_kind" = captain ]; then
          left='the earlier question still stands'
        fi
        restore_hold_body "$id" "$original_body" || true
      else
        # Nothing held the task before, or only a question refused just now.
        [ "$existing_held" != yes ] && [ "$existing_hold_kind" != captain ] \
          || original_body=$(fm_backlog_body_without_hold "$(decode_shown_value "$original_body")" | jq -Rs 'rtrimstr("\n")')
        if ! tasks_axi unhold "$id" >/dev/null 2>&1; then
          left=$still
          printf 'actionable: the question was refused but the captain hold on task %s is STILL THERE; lift it from the backlog root with: tasks-axi unhold %s\n' "$id" "$id" >&2
        fi
        restore_hold_body "$id" "$original_body" || true
      fi
      printf 'fm-captain-hold: the question on %s was refused for the reason above and %s; correct the question and ask again\n' "$id" "$left" >&2
      CAPTAIN_BACKLOG_CHANGED=0
      exit 1
    elif [ "$publish_rc" -ne 0 ]; then
      printf 'actionable: Quarterdeck was not updated for publish %s; the next supervision sync retries it\n' "$id" >&2
    fi
    if [ -n "$replaced" ]; then
      publish_parent_hold "$id" "$replaced" resolved reconciled '' "reconciled: $DECISION_TEXT" "$RESOLUTION_BY" "$DECISION_TEXT"
    fi
    publish_parent_hold "$id" "$occurrence" needs-decision "$reason" "$until"
  fi
  # A repeated hold may ask a different question even if it keeps its timestamp.
  rm -f -- "$DATA/$id/hold-pr-policy.json"
  # The captain hold took the place of a parked one, which only the script that
  # wrote it to the Plan can lift there.
  release_plan_pause "$id" "$existing_hold_kind"
  [ "$replied" = 0 ] \
    || printf 'the captain already answered this; read the answer on task %s, and ask a new question if one is left. If the words were a comment, answer on the same card with bin/fm-quarterdeck.sh reply %s "<answer>"\n' "$id" "$id" >&2
  printf '%s\n' "$id"
}

# The newest recorded answer, for a refusal that must show what was decided:
# the `Selected answer:` line when present, else the first line of the newest
# record's decision or evidence text.
newest_recorded_answer() {  # <shown-body>
  local body
  body=$(decode_shown_value "$1") || return 0
  printf '%s\n' "$body" | awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { seen++; if (seen > 1) exit }
    seen == 1 && /^Selected answer: / { sub(/^Selected answer: /, ""); sel = $0; next }
    seen == 1 && /^Answer as shown to the captain: / { sub(/^Answer as shown to the captain: /, ""); shown = $0; next }
    seen == 1 && /^Answer: / { sub(/^Answer: /, ""); ans = $0; next }
    seen == 1 && grab && NF { first = $0; grab = 0; next }
    seen == 1 && /^(Captain decision|Reconciliation evidence):$/ { grab = 1 }
    END {
      if (sel != "") print sel
      else if (shown != "") print shown
      else if (ans != "") print ans
      else if (first != "") print first
    }
  ' | cut -c1-300
}

# What the hold asks of the captain lives above the body's first resolution
# record, beside the stamp and any origin, so a resolution record's quoted words
# and an earlier lifecycle's values further down are never read or rewritten.
# With <keep> 1 a value not passed keeps what the current hold records; with 0
# (a new hold lifecycle) every value not passed is dropped.
write_hold_shape() {  # <task-id> <shown-body> <needs-or-empty> <options-given-0-or-1> <options-json> <consequences-json> <keep-0-or-1> <recommendation-or-empty> <documents-json-or-empty> <topic-or-empty> [<topic-title-or-empty>] [<needs-words-json-or-empty>] [<goes-ahead-json-or-empty>]
  local id=$1 body=$2 needs=$3 options_given=$4 options_json=$5 consequences_json=$6 keep=$7 recommend=$8 documents_json=$9 topic=${10} topic_title=${11:-} words=${12:-} goes=${13:-} old_goes old_words current rest header middle
  local old_needs old_options old_consequences old_documents old_topic old_topic_title new_body tmp record_re='^Resolution recorded by fm-(captain|decision)-hold[.]$'
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before recording what it needs"
  current=$(printf '%s\n' "$body" | awk -v re="$record_re" '$0 ~ re { exit } { print }')
  rest=$(printf '%s\n' "$body" | awk -v re="$record_re" '$0 ~ re { found = 1 } found { print }')
  old_needs=$(printf '%s\n' "$current" | sed -n 's/^Captain hold needs: //p' | head -1)
  old_options=$(printf '%s\n' "$current" | sed -n 's/^Captain hold options: //p' | head -1)
  old_consequences=$(printf '%s\n' "$current" | sed -n 's/^Captain hold consequences: //p' | head -1)
  old_documents=$(printf '%s\n' "$current" | sed -n 's/^Captain hold documents: //p' | head -1)
  old_topic=$(printf '%s\n' "$current" | sed -n 's/^Captain hold topic: //p' | head -1)
  old_topic_title=$(printf '%s\n' "$current" | sed -n 's/^Captain hold topic title: //p' | head -1)
  old_words=$(printf '%s\n' "$current" | sed -n 's/^Captain hold needs words: //p' | head -1)
  old_goes=$(printf '%s\n' "$current" | sed -n 's/^Captain hold goes ahead: //p' | head -1)
  if [ "$keep" = 1 ]; then
    [ -n "$needs" ] || needs=$old_needs
    [ -n "$goes" ] || [ "$needs" = decision ] || goes=$old_goes
    [ -n "$documents_json" ] || documents_json=$old_documents
    [ -n "$topic" ] || topic=$old_topic
    [ "$topic" = none ] || [ -n "$topic_title" ] || topic_title=$old_topic_title
    if [ "$options_given" = 0 ]; then
      options_json=$old_options
      consequences_json=$old_consequences
    fi
    [ -n "$words" ] || words=$old_words
  fi
  # A mark stays only on a choice still offered.
  [ -z "$words" ] || words=$(jq -c --argjson o "${options_json:-[]}" 'map(select(. as $w | $o | index([$w]))) | select(length > 0)' <<<"$words" 2>/dev/null)
  [ "$topic" != none ] || topic_title=''
  [ -z "$recommend" ] \
    || [ "$recommend" != "$(printf '%s\n' "$current" | sed -n 's/^Recommendation: //p' | head -1)" ] \
    || recommend=
  [ "$needs" != "$old_needs" ] || [ "$options_json" != "$old_options" ] || [ "$words" != "$old_words" ] || [ "$goes" != "$old_goes" ] \
    || [ "$consequences_json" != "$old_consequences" ] || [ "$documents_json" != "$old_documents" ] \
    || [ "$topic" != "$old_topic" ] || [ "$topic_title" != "$old_topic_title" ] || [ -n "$recommend" ] || return 0
  [ -z "$recommend" ] || current=$(printf '%s\n' "$current" | awk '!/^Recommendation: /')
  current=$(printf '%s\n' "$current" | awk '!/^Captain hold (needs|needs words|options|consequences|goes ahead|documents|topic|topic title): /')
  header=$(printf '%s\n' "$current" | awk '!NF { exit } { print }')
  middle=$(printf '%s\n' "$current" | awk 'started { print; next } !NF { started = 1 }' \
    | awk 'NF || begun { begun = 1; print }')
  new_body=$header
  [ -z "$needs" ] || new_body=$(printf '%s\nCaptain hold needs: %s' "$new_body" "$needs")
  [ -z "$options_json" ] || new_body=$(printf '%s\nCaptain hold options: %s' "$new_body" "$options_json")
  [ -z "$consequences_json" ] \
    || new_body=$(printf '%s\nCaptain hold consequences: %s' "$new_body" "$consequences_json")
  [ -z "$words" ] || new_body=$(printf '%s\nCaptain hold needs words: %s' "$new_body" "$words")
  [ -z "$goes" ] || new_body=$(printf '%s\nCaptain hold goes ahead: %s' "$new_body" "$goes")
  [ -z "$documents_json" ] || new_body=$(printf '%s\nCaptain hold documents: %s' "$new_body" "$documents_json")
  [ -z "$topic" ] || new_body=$(printf '%s\nCaptain hold topic: %s' "$new_body" "$topic")
  [ -z "$topic_title" ] || new_body=$(printf '%s\nCaptain hold topic title: %s' "$new_body" "$topic_title")
  [ -z "$recommend" ] || new_body=$(printf '%s\nRecommendation: %s' "$new_body" "$recommend")
  [ -z "$middle" ] || new_body=$(printf '%s\n\n%s' "$new_body" "$middle")
  [ -z "$rest" ] || new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-shape.XXXXXX") \
    || fail "cannot stage what the hold needs"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage what the hold needs for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    printf 'fm-captain-hold: could not record what hold %s needs\n' "$id" >&2
    return 1
  fi
  rm -f -- "$tmp"
}

# Record a resolution block beneath any leading active hold-set stamp,
# preserving the previous body below it and archiving the pristine original.
# Successful closure removes the stamp to restore resolution-first ordering.
write_resolution_record() {  # <task-id> <mode> <shown-body>
  local id=$1 mode=$2 body=$3 new_body tmp hold_set
  new_body=$(resolution_block "$mode" "$id")
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  hold_set=$(body_hold_set_timestamp "$body")
  if [ -n "$hold_set" ]; then
    body=${body#"Captain hold set: $hold_set"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
    new_body=$(printf 'Captain hold set: %s\n\n%s' "$hold_set" "$new_body")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-body.XXXXXX") \
    || fail "cannot stage the resolution record"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the resolution record for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the captain decision on $id"
  fi
  rm -f -- "$tmp"
}

write_superseded_record() {  # <task-id> <target-id> <shown-body>
  local id=$1 target=$2 body=$3 new_body tmp hold_set
  new_body=$(superseded_block "$target" "$id")
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  hold_set=$(body_hold_set_timestamp "$body")
  if [ -n "$hold_set" ]; then
    body=${body#"Captain hold set: $hold_set"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
    new_body=$(printf 'Captain hold set: %s\n\n%s' "$hold_set" "$new_body")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-superseded.XXXXXX") \
    || fail "cannot stage the supersession record"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the supersession record for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the supersession pointer on $id"
  fi
  rm -f -- "$tmp"
}

report_retained_artifact_failure() {  # <task-id> <marker-path>
  printf 'fm-captain-hold: cannot apply the artifact recorded for %s in %s: %s\n' \
    "$1" "$2" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2
}

apply_pending_retained_artifact() {  # <task-id>
  local id=$1 marker label
  local -a args=()
  RETAINED_CLOSE_ARGS=()
  marker=$(fm_backlog_close_marker_path "$STATE" "$id") || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" \
    || { report_retained_artifact_failure "$id" "$marker"; return 1; }
  [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = retain ] || return 0
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  case "${args[0]-}" in
    --pr|--report)
      if [ "${args[0]}" = --pr ] && label=$(fm_backlog_pr_note_label "${args[1]-}"); then
        RETAINED_CLOSE_ARGS=(--note "$label ${args[1]}")
        return 0
      fi
      fm_backlog_row_artifact_supported "$id" "${args[@]}" || return 0
      fm_backlog_mutate "$DATA" update "$id" "${args[@]}" \
        || { report_retained_artifact_failure "$id" "$marker"; return 1; }
      ;;
  esac
}

# A captain hold is released only in an attended session. The away daemon flag
# (state/.afk, bin/fm-wake-lib.sh fm_afk_mode) and the posture record
# (state/.afk-contract, bin/fm-afk-contract.sh mode) are both read: either one
# reading away refuses, a quiet record is a present captain, and no record is
# attended. The check runs before any write, so a refusal leaves the hold and
# the body untouched.
RELEASE_AWAY_REASON='the away-posture record exists, and a captain hold is released only by the captain in an attended session; retry --release after the return archives the record'
release_attended() {
  if [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; then
    return 1
  fi
  ! fm_afk_contract_away_present "$STATE"
}

# With questions in the Plan, settling a question never closes the work it sits
# on: the captain hold becomes a dated `future` hold, so the work neither starts
# nor closes until firstmate decides, and is ready again by itself when nobody
# does. `future` because nobody stopped the work, so no notice goes out. A row that is only a question still closes,
# and so does work whose cleanup already finished and kept the row for the
# question alone (a `retain` close marker).
SETTLED_WORK_REASON='the question on it is settled; the work stays open until firstmate starts it or closes it'
SETTLED_WORK_DAYS=7
day_after() {  # <days>
  date -d "+$1 days" +%Y-%m-%d 2>/dev/null || date -v "+$1d" +%Y-%m-%d
}
settles_only_question() {  # <task-show>
  questions_in_plan && [ "$(show_field "$1" state)" != "done" ] && [ "$(show_field_value "$1" kind)" != captain ]
}

# An answer already recorded on work it left open: nothing is left to close.
settled_and_open() {  # <task-show>
  settles_only_question "$1" && [ "$(show_field_value "$1" hold_kind)" != captain ]
}

leave_work_open() {  # <task-id>; 1 when this row closes instead, 2 on failure
  local id=$1 marker stored until
  task_show "$id" || return 2
  settles_only_question "$TASK_SHOW_OUTPUT" || return 1
  [ "$(show_field_value "$TASK_SHOW_OUTPUT" hold_kind)" = captain ] || return 0
  marker=$(fm_backlog_close_marker_path "$STATE" "$id") || return 2
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" || return 2
    [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" != retain ] || return 1
  fi
  stored=$(fm_hold_reason_encode "$SETTLED_WORK_REASON") || return 2
  until=$(day_after "$SETTLED_WORK_DAYS") || return 2
  tasks_axi hold "$id" --reason "$stored" --kind future --until "$until" >/dev/null || return 2
  quarterdeck_page work-hold "$id" "$SETTLED_WORK_REASON" --kind future --until "$until"
}

close_answered() {  # <task-id> <release-0-or-1>
  local rc=0
  if [ "$2" = 1 ]; then
    tasks_axi unhold "$1" >/dev/null
  else
    leave_work_open "$1" || rc=$?
    [ "$rc" -ne 0 ] || return 0
    [ "$rc" -eq 1 ] || return 1
    apply_pending_retained_artifact "$1" || return 1
    tasks_axi "done" "$1" "${RETAINED_CLOSE_ARGS[@]+"${RETAINED_CLOSE_ARGS[@]}"}" >/dev/null || return
    fm_plan_checks_finish "$DATA" "$STATE" "$1" "${RETAINED_CLOSE_ARGS[@]+"${RETAINED_CLOSE_ARGS[@]}"}"
  fi
}

remove_interrupted_answer_stamp() {  # <task-id>
  local id=$1 show body existing tmp
  task_show_or_fail "$id" "task $id disappeared after closing"
  # tasks-axi keeps a hold through a close, so a reopen would ask the question
  # again without its choices. A captain-kind row still identifies as a question
  # after unhold; non-captain work closed by a non-release answer keeps
  # hold_kind=captain as the mark separating it from delivered work. Every close
  # and retry of one passes here.
  if [ "$(show_field "$show" state)" = "done" ] \
    && [ "$(show_field_value "$show" kind)" = captain ] \
    && [ "$(show_field_value "$show" hold_kind)" = captain ]; then
    tasks_axi unhold "$id" >/dev/null || fail "could not end the captain hold on closed task $id"
  fi
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the closed body for $id"
  existing=$(body_hold_set_timestamp "$body")
  [ -n "$existing" ] || return 0
  body=${body#"Captain hold set: $existing"}
  case "$body" in
    $'\n\n'*) body=${body#$'\n\n'} ;;
    $'\n'*) body=${body#$'\n'} ;;
  esac
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-normalize.XXXXXX") \
    || fail "cannot stage the closed body for $id"
  if ! printf '%s\n' "$body" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not restore the resolution record ordering for $id"
  fi
  rm -f -- "$tmp"
}

require_answer_source() {  # <task-id> <source-or-empty>
  [ -n "$2" ] \
    || fail "task $1 has an open captain call; pass --source \"<where>\" so the captain's words say where they came from; nothing was changed"
}

# 0 only when the captain's own answer words are an unambiguous approval.
# A put-off, a question back, a caveat, or a no never counts.
answer_is_clear_approval() {  # <captain-words>
  local text lc
  text=$(printf '%s' "$1" | tr '\r\n\t' '   ' | sed 's/^[[:space:]"'"'"']*//; s/[[:space:]"'"'"']*$//')
  [ -n "$text" ] || return 1
  case "$text" in *'?'*) return 1 ;; esac
  lc=$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]')
  if printf '%s\n' "$lc" | grep -Eq '(^|[^a-z])(no|not|never|don'\''t|do not|cannot|can'\''t|won'\''t|reject|rejected|decline|declined|drop|dropped|cancel|cancelled|canceled|skip|stop|wait|waiting|hold|holding|later|defer|deferred|snooze|snoozed|someday|park|parked|pause|paused|put off|postpone|postponed|try again|revise|revision|redo|rework|change|instead|but|however|except|unless|maybe|perhaps|unsure|clarify|explain|what|why|how|when|where|which|who|should we|could we|can we|would we|do we|is there)([^a-z]|$)'; then
    return 1
  fi
  printf '%s\n' "$lc" | grep -Eq '^(yes|yep|yeah|approved|approve|accept|accepted|lgtm|looks good|sounds good|go ahead|ship it|do it|proceed|confirmed|agreed)([^a-z]|$)'
}

# After a captain answer settles a card, keep the Plan in step:
# 1. If the Plan item needs approval, is unfinished, and has no approval on
#    record yet, record the approval only when the answer is a clear approval
#    (never a put-off, question back, or no). When the backlog row is closed
#    and done_when=accepted, finish it in the Plan too.
# 2. If the Plan item is still at stage=review with done_when=accepted, print
#    one line for the team and queue one check wake so a Quarterdeck press
#    prompts the asking estate at once.
# A missing or unreadable Plan never blocks or fails the answer.
sync_plan_after_answer() {  # <task-id> <release-0-or-1> <answer-source>
  local id=$1 release=$2 answer_source=$3 plan_label item stage done_when needs_approval has_approval item_name open_checks
  local words summary qkey ctx row_state='' notice
  command -v work-axi >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
  plan_label=$(fm_plan_home_label "$FM_HOME" "$DATA" 2>/dev/null) || return 0
  [ -n "$plan_label" ] || return 0
  item=$(fm_run_timed 10 work-axi show "$id" --json 2>/dev/null) || return 0
  jq -e '.item.level == "task" and .item.closed_as == null' <<<"$item" >/dev/null 2>&1 || return 0
  stage=$(jq -r '.item.stage // ""' <<<"$item")
  done_when=$(jq -r '.item.done_when // ""' <<<"$item")
  needs_approval=$(jq -r 'if (.item.needs_approval == 1 or .item.needs_approval == true) then "1" else "0" end' <<<"$item")
  has_approval=$(jq -r 'if any(.decisions[]?; .needs == "approval" and .approval == "approved") then "1" else "0" end' <<<"$item")
  item_name=$(jq -r '.item.name // ""' <<<"$item")
  open_checks=$(jq -r '[.criteria[]? | select(.met == 0 or .met == false)] | length' <<<"$item")
  words=$(decision_words_from_text "$DECISION_TEXT")
  summary=$(decision_summary_from_text "$DECISION_TEXT")

  if [ "$needs_approval" = 1 ] && [ "$has_approval" = 0 ] && [ "$stage" != accepted ] && [ "$stage" != live ]; then
    if answer_is_clear_approval "$words"; then
      qkey=$(jq -r '[.decisions[]? | select(.state == "answered" and .needs != "approval") | .public_key // .key] | last // empty' <<<"$item")
      if [ -n "$qkey" ]; then
        ctx="Approval given in question $qkey"
      elif [ -n "$answer_source" ]; then
        ctx="Approval given via $answer_source"
      else
        ctx="Approval given on captain card"
      fi
      fm_run_timed 10 work-axi ask "$id" --key "$id:approval" --needs approval --home "$plan_label" \
        --question "Approve ${item_name:-$id}?" --context "$ctx" --by firstmate >/dev/null 2>&1 || true
      if fm_run_timed 10 work-axi answer "$id:approval" --home "$plan_label" --answer "$words" --approval approved --by human >/dev/null 2>&1; then
        has_approval=1
      fi
    fi
  fi

  if [ "$has_approval" = 1 ] && [ "$release" = 0 ] && [ "$done_when" = accepted ] \
    && [ "$stage" != accepted ] && [ "$stage" != live ]; then
    if task_show "$id"; then
      row_state=$(show_field "$TASK_SHOW_OUTPUT" state)
    fi
    if [ "$row_state" = "done" ]; then
      if [ "$open_checks" -eq 0 ]; then
        fm_run_timed 10 work-axi stage "$id" accepted --evidence "Captain approved: $summary" >/dev/null 2>&1 || true
      else
        fm_plan_checks_finish "$DATA" "$STATE" "$id" --note "Captain approved: $summary" >/dev/null 2>&1 || true
      fi
      if item=$(fm_run_timed 10 work-axi show "$id" --json 2>/dev/null); then
        stage=$(jq -r '.item.stage // ""' <<<"$item" 2>/dev/null) || :
      fi
    fi
  fi

  if [ "$stage" = review ] && [ "$done_when" = accepted ]; then
    notice="still at review; if this answer accepts it, run work-axi stage $id accepted with the answer as evidence, otherwise ask again or send it back to building"
    printf 'plan-review: %s %s\n' "$id" "$notice"
    if [ -d "$STATE" ] && command -v fm_wake_append >/dev/null 2>&1; then
      fm_wake_append check "review-open:$id" "check: review-open $id: $notice" >/dev/null 2>&1 || true
    fi
  fi
}

command_answer() {
  local id=${1:-} decision_file='' answer_source='' release=0 show state hold_kind body outcome recorded_mode occurrence
  local settle_reason='' settle_decision=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; decision_file=${1:-} ;;
      --source) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; answer_source=${1:-} ;;
      --release) release=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  if [ -n "$answer_source" ]; then
    validate_one_line source "$answer_source"
    ! is_blank "$answer_source" || fail "--source must not be blank"
    answer_source=$(sanitize_field "$answer_source")
  fi
  if [ "$release" = 1 ] && ! release_attended; then
    fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  load_decision "$decision_file"
  settle_decision=$(decision_summary_from_text "$DECISION_TEXT")
  RESOLUTION_SOURCE=$answer_source
  RESOLUTION_BY=''
  acquire_task_control_lock "$id"
  if [ "$release" = 1 ]; then
    fm_afk_contract_lock_hold "$STATE" || fail "task $id stays held: the away-posture record is locked"
    release_attended || fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  require_tasks_axi
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$release" = 1 ]; then outcome=released; else outcome=answered; fi
  # The occurrence the parent line names: the record about to be written is
  # one past those already in the body, and a retry names the newest one.
  occurrence=$(( $(resolution_record_count "$body") + 1 ))

  if [ "$state" = "done" ]; then
    local superseded_by
    superseded_by=$(recorded_superseded_by "$body" || true)
    [ -z "$superseded_by" ] \
      || fail "task $id is already superseded by $superseded_by; record the captain's answer on $superseded_by instead"
    if body_has_resolution_record "$body"; then
      # An exact compatible retry is an idempotent no-op; drift is rejected.
      [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
        || fail "captain-held task $id records a different captain decision"
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
        || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay"
      [ "$release" = 0 ] \
        || fail "task $id records this answer with mode ${recorded_mode:-unknown}; --release cannot reopen a closed task"
      remove_interrupted_answer_stamp "$id"
      if [ "$recorded_mode" = repaired ]; then
        settle_reason="captain answered (repaired${answer_source:+; $answer_source})"
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "answered (repaired)" "$settle_reason" captain "$settle_decision"
      else
        settle_reason="captain answered${answer_source:+ ($answer_source)}"
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered "$settle_reason" captain "$settle_decision"
      fi
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$release" = 0 ] || fail "task $id is already closed; --release cannot reopen it"
    # Closed outside this script: record the captain's answer retroactively.
    # tasks-axi keeps hold_kind through a close, so it is the surviving proof
    # this really was the captain's item rather than ordinary finished work.
    [ "$hold_kind" = captain ] \
      || fail "task $id was never held for the captain; nothing to record an answer on"
    require_answer_source "$id" "$answer_source"
    write_resolution_record "$id" repaired "$body"
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared while recording the answer"
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field "$show" state)" = "done" ] || fail "recording the answer reopened closed task $id"
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    settle_reason="captain answered (repaired${answer_source:+; $answer_source})"
    publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)" "$settle_reason" captain "$settle_decision"
    printf 'repaired: %s\n' "$id"
    sync_plan_after_answer "$id" 0 "$answer_source"
    return 0
  fi

  if [ "$hold_kind" = captain ]; then
    require_answer_source "$id" "$answer_source"
    # Actively the captain's item (a date-expired hold keeps its annotations
    # and stays answerable). A matching record means an interrupted close to
    # finish; a different digest is a NEW answer on a re-held task and gets
    # its own record on top. Either way the close mode is the caller's flag,
    # checked against an interrupted close's recorded mode so a retry cannot
    # silently flip a release into a close.
    settle_reason="captain ${outcome}${answer_source:+ ($answer_source)}"
    if body_has_resolution_record "$body" \
      && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      case "$recorded_mode" in
        released) [ "$release" = 1 ] || fail "task $id records this answer as a release; retry with --release" ;;
        answered|routed) [ "$release" = 0 ] || fail "task $id records this answer as a close; retry without --release" ;;
        *) fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay" ;;
      esac
      if ! close_answered "$id" "$release"; then
        fail "could not close answered captain-held task $id"
      fi
      remove_interrupted_answer_stamp "$id"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "$outcome" "$settle_reason" captain "$settle_decision"
      printf '%s: %s\n' "$outcome" "$id"
      sync_plan_after_answer "$id" "$release" "$answer_source"
      return 0
    fi
    write_resolution_record "$id" "$outcome" "$body"
    if ! close_answered "$id" "$release"; then
      fail "could not close answered captain-held task $id"
    fi
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared after closing"
    show=$TASK_SHOW_OUTPUT
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    publish_parent_resolution_then_retire "$id" "$occurrence" "$outcome" "$settle_reason" captain "$settle_decision"
    printf '%s: %s\n' "$outcome" "$id"
    sync_plan_after_answer "$id" "$release" "$answer_source"
    return 0
  fi

  # Not held and not closed: only an already-recorded release, or an answer that
  # left the work open, replays cleanly.
  if body_has_resolution_record "$body"; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different captain decision with mode ${recorded_mode:-unknown}"
    if [ "$release" = 0 ] && closed_answer_replay_mode_compatible "$recorded_mode" "$body" && settled_and_open "$show"; then
      remove_interrupted_answer_stamp "$id"
      settle_reason="captain answered${answer_source:+ ($answer_source)}"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered "$settle_reason" captain "$settle_decision"
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$recorded_mode" = released ] && [ "$release" = 1 ] \
      || fail "task $id records this answer with mode ${recorded_mode:-unknown}; replay requires matching --release"
    remove_interrupted_answer_stamp "$id"
    settle_reason="captain released${answer_source:+ ($answer_source)}"
    publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released "$settle_reason" captain "$settle_decision"
    printf 'released: %s\n' "$id"
    return 0
  fi
  fail "task $id is not held for the captain; hold it first or name the right task"
}

restore_reopened_quarterdeck_rec() {  # <key> <kind> <occurrence>
  local qd_key=$1 kind=$2 occ=$3 mode=release
  [ -n "$qd_key" ] && quarterdeck_enabled || return 0
  [ "$kind" != captain ] || mode='done'
  # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell like the other Quarterdeck reads.
  ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
    fm_quarterdeck_parse_key "$qd_key" || exit 0
    fm_quarterdeck_lock "$STATE" || exit 1
    file=$(fm_quarterdeck_rec_path "$STATE" "$qd_key") || { fm_quarterdeck_unlock "$STATE"; exit 1; }
    fm_quarterdeck_rec_set "$file" key "$qd_key" \
      && fm_quarterdeck_rec_set "$file" mode "$mode" \
      && fm_quarterdeck_rec_set "$file" occurrence "$occ" \
      && fm_quarterdeck_rec_set "$file" captain_replied '' \
      && fm_quarterdeck_rec_set "$file" owed '' \
      && fm_quarterdeck_rec_set "$file" digest ''
    rc=$?
    fm_quarterdeck_unlock "$STATE"
    exit "$rc" ) || printf 'actionable: could not restore Quarterdeck record for %s\n' "$qd_key" >&2
}

command_reopen() {
  local id=${1:-} words_file='' overrule_source='' hold_set='' fallback_reason='' qd_key='' overrule_id=''
  local comment=0 until='' note_lead='Captain overruled supervisor close'
  local words digest show state kind hold_kind stored_reason plain_reason decoded res_count occurrence
  local saved_reason saved_until
  local above below header note_key above_other existing_stamp orig_origin orig_needs orig_options orig_consequences orig_documents orig_topic orig_topic_title orig_recommend orig_words orig_goes_ahead
  local key_meta='' key_task='' key_occ='' key_number='' key_stamp='' newest_mode='' resume=0
  local first_line rest_lines note_block new_body tmp record_re='^Resolution recorded by fm-(captain|decision)-hold[.]$'
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --words-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; words_file=${1:-} ;;
      --source) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; overrule_source=${1:-} ;;
      --hold-set) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; hold_set=${1:-} ;;
      --reason) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; fallback_reason=${1:-} ;;
      --quarterdeck-key) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; qd_key=${1:-} ;;
      --overrule-id) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; overrule_id=${1:-} ;;
      --comment) comment=1 ;;
      --until) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; until=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$words_file" ] || fail "--words-file is required"
  [ -f "$words_file" ] || fail "words file does not exist: $words_file"
  words=$(cat "$words_file")
  ! is_blank "$words" || fail "words file must not be blank"
  [ "$(printf '%s' "$words" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "words file exceeds 8192 bytes"
  digest=$(sha256_text "$words")
  overrule_id=$(sanitize_field "$overrule_id")
  note_key="digest: $digest"
  [ -z "$overrule_id" ] || note_key="overrule: $overrule_id"
  overrule_source=$(sanitize_field "$overrule_source")
  if [ "$comment" -eq 1 ]; then
    [ -z "$qd_key" ] || fail "--comment gives the task a new card, so it takes no --quarterdeck-key"
    case "$until" in
      ''|[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
    note_lead='Captain comment had closed this task'
    [ -n "$overrule_source" ] || overrule_source=manual
  else
    [ -z "$until" ] || fail "--until needs --comment"
    [ -n "$overrule_source" ] || overrule_source='Quarterdeck overrule'
  fi
  if [ -n "$qd_key" ]; then
    # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell like the other Quarterdeck reads.
    key_meta=$( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
      fm_quarterdeck_parse_key "$qd_key" || exit 1
      printf '%s\t%s\t%s\n' "$FM_QUARTERDECK_KEY_TASK" "$FM_QUARTERDECK_KEY_OCCURRENCE" "$FM_QUARTERDECK_KEY_STAMP" ) \
      || fail "invalid --quarterdeck-key: $qd_key"
    key_task=${key_meta%%$'\t'*}
    key_meta=${key_meta#*$'\t'}
    key_occ=${key_meta%%$'\t'*}
    key_stamp=${key_meta#*$'\t'}
    key_number=$key_occ
    # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell like the other Quarterdeck reads.
    key_occ=$( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"; fm_quarterdeck_call_occurrence "$key_number" )
    [ "$key_task" = "$id" ] || fail "card key $qd_key belongs to task $key_task, not $id"
    if [ -z "$hold_set" ] && [ "${#key_stamp}" -eq 14 ]; then
      hold_set="${key_stamp:0:4}-${key_stamp:4:2}-${key_stamp:6:2}T${key_stamp:8:2}:${key_stamp:10:2}:${key_stamp:12:2}Z"
    fi
  fi
  if [ -n "$hold_set" ]; then
    case "$hold_set" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
      *) fail "--hold-set must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp" ;;
    esac
  fi
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  kind=$(show_field_value "$show" kind)
  hold_kind=$(show_field_value "$show" hold_kind)
  decoded=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the body for $id"
  res_count=$(resolution_record_count "$(show_field "$show" body)")
  occurrence=$(( res_count + 1 ))
  above=$(printf '%s\n' "$decoded" | awk -v re="$record_re" '$0 ~ re { exit } { print }')
  below=$(printf '%s\n' "$decoded" | awk -v re="$record_re" '$0 ~ re { found = 1 } found { print }')
  # 1. Replay detection always precedes the currency check so a replayed
  # capture never reports "not applied" after an Overrule already succeeded.
  if [ -n "$overrule_id" ]; then
    case "$below" in
      *"$note_lead ("*"$note_key):"*)
        printf 'replayed: %s\n' "$id"
        return 0
        ;;
    esac
  fi
  case "$above" in
    *"$note_lead ("*"$note_key):"*)
      if [ "$state" != "done" ]; then
        resume=1
      elif [ -n "$overrule_id" ]; then
        printf 'replayed: %s\n' "$id"
        return 0
      fi
      ;;
  esac
  # 2. Single currency rule under the task control lock: reopen only when this
  # card's call is the latest captain call on the task (never over a newer open
  # or closed question, and never undoing this card's own captain answer).
  if [ "$resume" -eq 1 ]; then
    :
  elif [ "$state" != "done" ] && [ "$hold_kind" = captain ]; then
    existing_stamp=$(body_hold_set_timestamp "$decoded")
    if [ -n "$hold_set" ] && [ -n "$existing_stamp" ] && [ "$hold_set" != "$existing_stamp" ]; then
      fail "a newer question is already open on task $id"
    fi
    if [ -n "$qd_key" ]; then
      if [ "$res_count" -ge "$key_occ" ]; then
        case "$above" in
          *"Captain overruled supervisor close ("*"card: $qd_key;"*) ;;
          *) fail "a newer question is already open on task $id" ;;
        esac
      fi
      if quarterdeck_enabled; then
        local newer_card=0
        # shellcheck disable=SC1091 # Linted on its own; sourced in a subshell like the other Quarterdeck reads.
        ( . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
          for f in "$(fm_quarterdeck_items_dir "$STATE")/$id".*.*.rec "$STATE/attention/items/$id".*.*.rec; do
            [ -e "$f" ] || continue
            k=$(fm_quarterdeck_rec_get "$f" key)
            fm_quarterdeck_parse_key "$k" || continue
            [ "$FM_QUARTERDECK_KEY_TASK" = "$id" ] || continue
            [ "$k" != "$qd_key" ] || continue
            if [ "$FM_QUARTERDECK_KEY_STAMP" -gt "$key_stamp" ] \
              || { [ "$FM_QUARTERDECK_KEY_STAMP" = "$key_stamp" ] && [ "$FM_QUARTERDECK_KEY_OCCURRENCE" -gt "$key_number" ]; }; then
              exit 3
            fi
          done ) || newer_card=$?
        [ "$newer_card" -ne 3 ] \
          || fail "a newer question is already open on task $id"
      fi
    fi
  else
    newest_mode=$(recorded_resolution_mode "$(show_field "$show" body)" || true)
    if [ -n "$qd_key" ]; then
      if [ "$res_count" -eq 0 ]; then
        [ "$key_occ" -le 1 ] || fail "cannot confirm card $qd_key is the latest captain call on task $id"
      elif [ "$res_count" -lt "$key_occ" ]; then
        [ "$key_occ" -le $((res_count + 1)) ] \
          || fail "cannot confirm card $qd_key is the latest captain call on task $id"
      elif [ "$res_count" -eq "$key_occ" ]; then
        case "$newest_mode" in
          answered|released|repaired|parked|routed)
            fail "card $qd_key was resolved by the captain (mode $newest_mode), not a supervisor close"
            ;;
        esac
      else
        case "$newest_mode" in
          answered|released|repaired|parked|routed)
            fail "a newer captain question was already answered on task $id"
            ;;
        esac
        # Every resolution written after key_occ must belong to an Overrule of
        # this exact card; otherwise a newer question was asked and closed.
        if ! printf '%s\n' "$below" | awk -v re="$record_re" -v need="$((res_count - key_occ))" -v tag="card: $qd_key;" '
          $0 ~ re {
            if (blk > 0 && blk <= need && !has_tag) { bad = 1; exit }
            blk++
            has_tag = 0
            next
          }
          blk > 0 && blk <= need && index($0, "Captain overruled supervisor close (") > 0 && index($0, tag) > 0 {
            has_tag = 1
          }
          END {
            if (bad || blk < need || (blk <= need && !has_tag)) exit 1
          }
        '; then
          fail "a newer captain question already superseded card $qd_key on task $id"
        fi
      fi
    elif [ "$comment" -eq 1 ]; then
      case "$newest_mode" in
        answered|released) ;;
        *) fail "task $id was not last closed by an answer, so no comment closed it" ;;
      esac
    else
      case "$newest_mode" in
        answered|released|repaired|parked|routed)
          fail "task $id was last resolved by the captain (mode $newest_mode), not a supervisor close"
          ;;
      esac
    fi
  fi
  if [ "$state" = "done" ]; then
    tasks_axi reopen "$id" >/dev/null || fail "could not reopen task $id"
    task_show_or_fail "$id" "task $id disappeared while reopening it"
    [ "$(show_field "$show" state)" != "done" ] || fail "task $id stayed closed after reopen"
  fi
  stored_reason=$(show_field_value "$show" hold_reason)
  saved_until=$(show_field_value "$show" hold_until)
  if [ "$(show_field_value "$show" hold_kind)" != captain ]; then
    header=$(printf '%s\n' "$below" | awk '!NF { exit } { print }')
    saved_reason=$(sed -n 's/^Captain hold reason: //p' <<<"$header" | head -1)
    if [ -n "$saved_reason" ]; then
      stored_reason=$saved_reason
      saved_until=$(sed -n 's/^Captain hold until: //p' <<<"$header" | head -1)
    fi
  fi
  [ "$comment" -eq 0 ] || [ -n "$until" ] || until=$saved_until
  if is_blank "$stored_reason"; then
    if ! is_blank "$fallback_reason"; then
      stored_reason=$(fm_hold_reason_encode "$fallback_reason") || fail "could not encode the hold reason"
    else
      stored_reason=$(fm_hold_reason_encode "$note_lead") || fail "could not encode the hold reason"
    fi
  fi
  plain_reason=$(jq -cn --arg r "$stored_reason" '{records:[{hold_reason:$r}]}' \
    | fm_hold_reason_decode_stream json | jq -r '.records[0].hold_reason') \
    || plain_reason=$stored_reason
  if [ "$resume" -eq 0 ]; then
    decoded=$(decode_shown_value "$(show_field "$show" body)") \
      || fail "could not decode the body for $id"
    existing_stamp=$(body_hold_set_timestamp "$decoded")
    if [ -z "$hold_set" ]; then
      hold_set=${existing_stamp:-${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}}
    fi
    above=$(printf '%s\n' "$decoded" | awk -v re="$record_re" '$0 ~ re { exit } { print }')
    below=$(printf '%s\n' "$decoded" | awk -v re="$record_re" '$0 ~ re { found = 1 } found { print }')
    header=$above
    if is_blank "$above"; then
      header=$(printf '%s\n' "$below" | awk -v re="$record_re" '$0 ~ re && ++seen > 1 { exit } { print }')
    fi
    orig_origin=$(printf '%s\n' "$header" | sed -n 's/^Captain hold origin: //p' | head -1)
    orig_needs=$(printf '%s\n' "$header" | sed -n 's/^Captain hold needs: //p' | head -1)
    orig_options=$(printf '%s\n' "$header" | sed -n 's/^Captain hold options: //p' | head -1)
    orig_consequences=$(printf '%s\n' "$header" | sed -n 's/^Captain hold consequences: //p' | head -1)
    orig_words=$(printf '%s\n' "$header" | sed -n 's/^Captain hold needs words: //p' | head -1)
    orig_goes_ahead=$(printf '%s\n' "$header" | sed -n 's/^Captain hold goes ahead: //p' | head -1)
    orig_documents=$(printf '%s\n' "$header" | sed -n 's/^Captain hold documents: //p' | head -1)
    orig_topic=$(printf '%s\n' "$header" | sed -n 's/^Captain hold topic: //p' | head -1)
    orig_topic_title=$(printf '%s\n' "$header" | sed -n 's/^Captain hold topic title: //p' | head -1)
    orig_recommend=$(printf '%s\n' "$header" | sed -n 's/^Recommendation: //p' | head -1)
    above_other=$(printf '%s\n' "$above" \
      | awk '!/^(Captain hold (set|origin|needs|needs words|options|consequences|goes ahead|documents|topic|topic title)|Recommendation): /' \
      | awk 'NF || started { started = 1; print }')
    first_line=$(first_non_empty_line "$words")
    rest_lines=$(printf '%s\n' "$words" | awk '
      !found && /[^[:space:]]/ { found = 1; next }
      found { print }
    ')
    # Quoted, so no typed line can pass for one of this body's records.
    [ "$comment" -eq 0 ] || [ -z "$rest_lines" ] || rest_lines=$(printf '%s\n' "$rest_lines" | sed 's/^/> /')
    note_block="$note_lead ($overrule_source; ${qd_key:+card: $qd_key; }$note_key): $first_line"
    [ -z "$rest_lines" ] || note_block=$(printf '%s\n%s' "$note_block" "$rest_lines")
    new_body=$(printf 'Captain hold set: %s' "$hold_set")
    [ -z "$orig_origin" ] || new_body=$(printf '%s\nCaptain hold origin: %s' "$new_body" "$orig_origin")
    [ -z "$orig_needs" ] || new_body=$(printf '%s\nCaptain hold needs: %s' "$new_body" "$orig_needs")
    [ -z "$orig_options" ] || new_body=$(printf '%s\nCaptain hold options: %s' "$new_body" "$orig_options")
    [ -z "$orig_consequences" ] || new_body=$(printf '%s\nCaptain hold consequences: %s' "$new_body" "$orig_consequences")
    [ -z "$orig_words" ] || new_body=$(printf '%s\nCaptain hold needs words: %s' "$new_body" "$orig_words")
    [ -z "$orig_goes_ahead" ] || new_body=$(printf '%s\nCaptain hold goes ahead: %s' "$new_body" "$orig_goes_ahead")
    [ -z "$orig_documents" ] || new_body=$(printf '%s\nCaptain hold documents: %s' "$new_body" "$orig_documents")
    [ -z "$orig_topic" ] || new_body=$(printf '%s\nCaptain hold topic: %s' "$new_body" "$orig_topic")
    [ -z "$orig_topic_title" ] || new_body=$(printf '%s\nCaptain hold topic title: %s' "$new_body" "$orig_topic_title")
    [ -z "$orig_recommend" ] || new_body=$(printf '%s\nRecommendation: %s' "$new_body" "$orig_recommend")
    new_body=$(printf '%s\n\n%s' "$new_body" "$note_block")
    [ -z "$above_other" ] || new_body=$(printf '%s\n\n%s' "$new_body" "$above_other")
    [ -z "$below" ] || new_body=$(printf '%s\n\n%s' "$new_body" "$below")
    tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-reopen.XXXXXX") \
      || fail "cannot stage the reopened body for $id"
    if ! printf '%s\n' "$new_body" > "$tmp" \
      || ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
      rm -f -- "$tmp"
      fail "could not record the captain's overrule on $id"
    fi
    rm -f -- "$tmp"
  fi
  if [ "$resume" -eq 0 ] || [ "$hold_kind" != captain ]; then
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain ${until:+--until "$until"} >/dev/null \
      || fail "could not restore the captain hold on $id"
  fi
  task_show_or_fail "$id" "task $id disappeared while restoring its captain hold"
  [ "$(show_field_value "$show" hold_kind)" = captain ] || fail "task $id did not retain its captain hold"
  release_plan_pause "$id" "$hold_kind"
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  restore_reopened_quarterdeck_rec "$qd_key" "$kind" "$occurrence"
  publish_parent_hold "$id" "$occurrence" needs-decision "$plain_reason" "$until"
  quarterdeck_page publish "$id"
  printf 'reopened: %s\n' "$id"
}

command_supersede() {
  local id=${1:-} target='' archived=0 archived_status=0 show backend_id state kind hold_kind body decoded source_origin occurrence existing_superseded settle_by settle_decision=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --by) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; target=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  validate_slug replacement-id "$target"
  [ "$id" != "$target" ] || fail "task $id cannot supersede itself"
  acquire_task_control_lock "$id"
  require_tasks_axi
  if task_show "$id"; then
    archived=0
  else
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $id"
    if task_show_archived "$id"; then
      archived=1
    else
      archived_status=$?
      [ "$archived_status" -ne 124 ] || exit 124
      fail "captain-held task $id is absent from this home's configured backlog and Done archive (data directory $DATA)"
    fi
  fi
  show=$TASK_SHOW_OUTPUT
  backend_id=$(show_field_value "$show" id)
  state=$(show_field "$show" state)
  kind=$(show_field_value "$show" kind)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  decoded=$(decode_shown_value "$body") \
    || fail "could not decode the body for $id"
  source_origin=$(body_hold_origin "$decoded")
  occurrence=$(( $(resolution_record_count "$body") + 1 ))

  if [ "$state" != "done" ] && [ "$kind" != captain ]; then
    fail "task $id is open and not a decision-only captain task (kind ${kind:-unspecified}); supersede refuses to close unfinished work"
  fi

  walk_supersede_chain supersede "$id" "$backend_id" "$target" "$source_origin"
  target=$RESOLVED_TARGET_ID
  [ -z "$RESOLVED_TARGET_TITLE" ] || settle_decision="Superseded by: $(sanitize_field "$RESOLVED_TARGET_TITLE" | cut -c1-240)"
  settle_by=$(default_supervisor_actor)
  RESOLUTION_BY=$settle_by

  existing_superseded=$(recorded_superseded_by "$body" || true)
  if [ -n "$existing_superseded" ]; then
    [ "$existing_superseded" = "$target" ] \
      || fail "task $id is already superseded by $existing_superseded; it cannot be pointed to $target"
    if [ "$archived" = 1 ]; then
      rm -f -- "$DATA/$id/hold-pr-policy.json"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "superseded by $target" "superseded by $target" "$settle_by" "$settle_decision"
      printf 'superseded: %s -> %s\n' "$id" "$target"
      return 0
    fi
    if [ "$state" != "done" ]; then
      FM_BACKLOG_CLOSE_DISCARDED=1
      close_answered "$id" 0 || fail "could not close superseded captain-held task $id"
    fi
    remove_interrupted_answer_stamp "$id"
    rm -f -- "$DATA/$id/hold-pr-policy.json"
    publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "superseded by $target" "superseded by $target" "$settle_by" "$settle_decision"
    printf 'superseded: %s -> %s\n' "$id" "$target"
    return 0
  fi

  if [ "$state" = "done" ]; then
    if body_has_resolution_record "$body"; then
      fail "task $id already records a captain resolution; a resolved call cannot be marked superseded"
    fi
    [ "$hold_kind" = captain ] || [ "$kind" = captain ] \
      || fail "task $id was never held for the captain; nothing to supersede"
    if [ "$archived" = 1 ]; then
      write_archived_superseded_record "$id" "$target" "$body"
      task_show_archived "$id" \
        || fail "archived task $id could not be read back after recording its supersession pointer"
      [ "$(recorded_superseded_by "$(show_field "$TASK_SHOW_OUTPUT" body)" || true)" = "$target" ] \
        || fail "archived task $id did not retain its supersession pointer"
    else
      write_superseded_record "$id" "$target" "$body"
      remove_interrupted_answer_stamp "$id"
      task_show "$id" || fail "task $id disappeared while recording its supersession pointer"
      [ "$(show_field "$TASK_SHOW_OUTPUT" state)" = "done" ] \
        || fail "recording the supersession pointer reopened closed task $id"
      [ "$(recorded_superseded_by "$(show_field "$TASK_SHOW_OUTPUT" body)" || true)" = "$target" ] \
        || fail "captain-held task $id did not retain its supersession pointer"
    fi
    rm -f -- "$DATA/$id/hold-pr-policy.json"
    publish_parent_resolution_then_retire "$id" "$occurrence" "superseded by $target" "superseded by $target" "$settle_by" "$settle_decision"
    printf 'superseded: %s -> %s\n' "$id" "$target"
    return 0
  fi

  [ "$hold_kind" = captain ] \
    || fail "task $id is not held for the captain; hold it first or name the right task"
  write_superseded_record "$id" "$target" "$body"
  FM_BACKLOG_CLOSE_DISCARDED=1
  close_answered "$id" 0 || fail "could not close superseded captain-held task $id"
  remove_interrupted_answer_stamp "$id"
  task_show "$id" || fail "task $id disappeared after closing"
  [ "$(recorded_superseded_by "$(show_field "$TASK_SHOW_OUTPUT" body)" || true)" = "$target" ] \
    || fail "captain-held task $id did not retain its supersession pointer"
  rm -f -- "$DATA/$id/hold-pr-policy.json"
  publish_parent_resolution_then_retire "$id" "$occurrence" "superseded by $target" "superseded by $target" "$settle_by" "$settle_decision"
  printf 'superseded: %s -> %s\n' "$id" "$target"
}

command_defer() {
  local id=${1:-} until='' show reason plain occurrence
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --until) shift; until=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  case "$until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
    *) fail "--until must be a YYYY-MM-DD date: $until" ;;
  esac
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  [ "$(show_field "$show" state)" != "done" ] || fail "task $id is already closed; there is nothing to defer"
  [ "$(show_field_value "$show" hold_kind)" = captain ] \
    || fail "task $id is not held for the captain; there is no captain call to defer"
  reason=$(show_field_value "$show" hold_reason)
  if is_blank "$reason" || [ "$reason" = - ]; then
    fail "task $id has no recorded reason; record it with: fm-captain-hold.sh hold $id --reason ... --until $until"
  fi
  if [ "$(show_field_value "$show" hold_until)" != "$until" ]; then
    tasks_axi hold "$id" --reason "$reason" --kind captain --until "$until" >/dev/null \
      || fail "could not defer task $id"
  fi
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  plain=$(jq -cn --arg r "$reason" '{records:[{hold_reason:$r}]}' | fm_hold_reason_decode_stream json \
    | jq -r '.records[0].hold_reason') || plain=$reason
  publish_parent_hold "$id" "$occurrence" needs-decision "$plain" "$until"
  quarterdeck_page publish "$id"
  printf '%s\n' "$id"
}

command_comment() {
  local id=${1:-} words_file='' source=manual comment_id='' words show body marker stamp tmp
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || { usage >&2; exit 2; }
    case "$1" in
      --words-file) words_file=$2 ;;
      --source) source=$(sanitize_field "$2") ;;
      --comment-id) comment_id=$(sanitize_field "$2") ;;
      *) usage >&2; exit 2 ;;
    esac
    shift 2
  done
  validate_slug task-id "$id"
  [ -n "$words_file" ] || fail "--words-file is required"
  [ -f "$words_file" ] || fail "words file does not exist: $words_file"
  words=$(cat "$words_file")
  ! is_blank "$words" || fail "words file must not be blank"
  [ "$(printf '%s' "$words" | LC_ALL=C wc -c | tr -d ' ')" -le 65536 ] \
    || fail "words file exceeds 65536 bytes"
  marker="digest: $(sha256_text "$words")"
  [ -z "$comment_id" ] || marker="comment: $comment_id"
  acquire_task_control_lock "$id"
  require_tasks_axi
  command_open "$id" || fail "task $id is not an open captain call; there is nothing to comment on"
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  case "$body" in
    *"Captain comment: "*"; $marker)"*) printf 'replayed: %s\n' "$id"; return 0 ;;
  esac
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-comment.XXXXXX") \
    || fail "cannot stage the comment"
  # Quoted line by line, so no typed line can pass for one of this body's records.
  if ! printf '%s\n\nCaptain comment: %s (%s; %s)\n%s\n' "$body" "$stamp" "$source" "$marker" \
    "$(printf '%s\n' "$words" | tr -d '\r' | sed 's/^/> /')" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the comment on $id"
  fi
  rm -f -- "$tmp"
  command_open "$id" || fail "recording the comment released captain-held task $id"
  printf 'recorded: %s\n' "$id"
}

command_pause() {
  local id=${1:-} reason='' until='' ask_words='' show state hold_kind stored_reason
  local -a ends=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; reason=${1:-} ;;
      --until) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; until=${1:-} ;;
      --asked) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; ask_words=${1:-}
        ! is_blank "$ask_words" || fail "--asked needs the captain's own words" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  ! is_blank "$reason" || fail "reason must not be empty"
  stored_reason=$(fm_hold_reason_encode "$reason") || fail "could not encode the hold reason"
  if [ -n "$until" ]; then
    case "$until" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
  fi
  if questions_in_plan; then
    [ -n "$until$ask_words" ] \
      || fail "a pause needs what ends it: --until YYYY-MM-DD, the day the work is looked at again, or --asked \"<their words>\" when the captain asked for it; when it waits for another task, use: work-axi needs $id <other task>"
    [ -z "$until" ] || [[ "$until" > "$(date +%Y-%m-%d)" ]] || fail "--until $until has come already: give a later day"
  fi
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  [ "$state" != "done" ] || fail "task $id is already closed; there is nothing to pause"
  hold_kind=$(show_field_value "$show" hold_kind)
  [ "$hold_kind" != captain ] \
    || fail "task $id is under an open captain hold; answer it or park it first so pausing does not silently withdraw a question"
  if [ -n "$ask_words" ]; then ends=(--asked "$ask_words"); else ends=(--stopped-by-team); fi
  [ -z "$until" ] || ends+=(--until "$until")
  # The Plan is asked first, so a pause it refuses leaves the list as it was.
  quarterdeck_page work-hold "$id" "$reason" "${ends[@]}"
  [ "$QUARTERDECK_REFUSED" = 0 ] || fail "task $id was not paused: the Plan refused it for the reason above"
  if [ -n "$until" ]; then
    tasks_axi hold "$id" --reason "$stored_reason" --kind parked --until "$until" >/dev/null \
      || fail "could not pause task $id"
  else
    tasks_axi hold "$id" --reason "$stored_reason" --kind parked >/dev/null \
      || fail "could not pause task $id"
  fi
  task_show_or_fail "$id" "task $id disappeared while pausing it"
  [ "$(show_field_value "$show" hold_kind)" = parked ] || fail "task $id did not retain its parked hold"
  printf 'paused: %s\n' "$id"
}

# "Not sure I ever want this": record the captain's words, then trade the
# captain hold for a parked hold so the task stays in the backlog, is not
# dispatched, and stops being a captain call.
command_park() {
  local id=${1:-} decision_file='' park_source='' show state hold_kind body occurrence recorded_mode today stored_reason settle_reason settle_decision=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; decision_file=${1:-} ;;
      --source) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; park_source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  if [ -n "$park_source" ]; then
    validate_one_line source "$park_source"
    ! is_blank "$park_source" || fail "--source must not be blank"
    park_source=$(sanitize_field "$park_source")
  fi
  load_decision "$decision_file"
  settle_decision=$(decision_summary_from_text "$DECISION_TEXT")
  RESOLUTION_SOURCE=$park_source
  RESOLUTION_BY=''
  settle_reason="parked by captain${park_source:+ ($park_source)}"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  [ "$state" != "done" ] || fail "task $id is already closed; there is nothing to park"
  [ "$hold_kind" != captain ] || require_answer_source "$id" "$park_source"
  occurrence=$(( $(resolution_record_count "$body") + 1 ))
  if body_has_resolution_record "$body" \
    && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$recorded_mode" = parked ] \
      || fail "task $id records this answer with mode ${recorded_mode:-unknown}; it is not a park replay"
    occurrence=$((occurrence - 1))
    if [ "$hold_kind" = parked ]; then
      quarterdeck_page work-hold "$id" \
        "$(jq -cn --arg r "$(show_field_value "$show" hold_reason)" '{records:[{hold_reason:$r}]}' | fm_hold_reason_decode_stream json | jq -r '.records[0].hold_reason')" \
        --asked "$DECISION_TEXT"
      publish_parent_resolution_then_retire "$id" "$occurrence" parked "$settle_reason" captain "$settle_decision"
      printf 'parked: %s\n' "$id"
      return 0
    fi
  else
    [ "$hold_kind" = captain ] \
      || fail "task $id is not held for the captain; there is no captain call to park"
    write_resolution_record "$id" parked "$body"
  fi
  today=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  today=${today%%T*}
  stored_reason=$(fm_hold_reason_encode "captain $today: not sure I ever want this") \
    || fail "could not encode the parked hold reason"
  tasks_axi hold "$id" --reason "$stored_reason" --kind parked >/dev/null \
    || fail "could not park task $id; its captain answer is recorded and a retry finishes the park"
  rm -f -- "$DATA/$id/hold-pr-policy.json"
  remove_interrupted_answer_stamp "$id"
  task_show_or_fail "$id" "task $id disappeared while parking it"
  [ "$(show_field_value "$show" hold_kind)" = parked ] || fail "task $id did not retain its parked hold"
  body_has_resolution_record "$(show_field "$show" body)" \
    || fail "parked task $id did not retain its durable resolution record"
  quarterdeck_page work-hold "$id" "captain $today: not sure I ever want this" --asked "$DECISION_TEXT"
  publish_parent_resolution_then_retire "$id" "$occurrence" parked "$settle_reason" captain "$settle_decision"
  printf 'parked: %s\n' "$id"
}

# --- the one keyed-answer intake, and the source bindings that feed it --------

BINDING_DIR="$STATE/decision-bindings"
BINDING_SCHEMA=fm-decision-binding.v1

validate_source_id() {  # <source-id>
  validate_slug source-id "$1"
  [ "${#1}" -le 64 ] || fail "source-id must be at most 64 characters: $1"
}

binding_path() { printf '%s/%s.origin\n' "$BINDING_DIR" "$1"; }

# The stored binding value, or empty when the source is unbound. An unreadable
# or wrong-schema record is a hard error rather than a silent "unbound":
# feeding nothing is the safe direction only when it is a deliberate choice,
# never when it is a corrupted record.
read_binding() {  # <source-id>
  local path origin schema
  path=$(binding_path "$1")
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || fail "decision binding is unsafe: $path"
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$BINDING_SCHEMA" ] || fail "decision binding has an incompatible schema: $path"
  origin=$(sed -n 's/^origin=//p' "$path" | head -1)
  if [ "$origin" != "$BINDING_ANY" ]; then
    case "$origin" in
      ''|*[!A-Za-z0-9._-]*) fail "decision binding has an invalid origin id: $path" ;;
    esac
  fi
  printf '%s\n' "$origin"
}

command_bind() {
  local source=${1:-} origin=${2:-} dest tmp
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  if [ -z "$origin" ] || [ "$origin" = --any-origin ]; then
    origin=$BINDING_ANY
  else
    validate_slug legacy-origin "$origin"
  fi
  (umask 077; mkdir -p "$BINDING_DIR") || fail "cannot create $BINDING_DIR"
  [ -d "$BINDING_DIR" ] && [ ! -L "$BINDING_DIR" ] || fail "decision binding dir is unsafe: $BINDING_DIR"
  dest=$(binding_path "$source")
  tmp=$(umask 077; mktemp "$BINDING_DIR/.origin.XXXXXX") || fail "cannot stage the decision binding"
  if ! { printf 'schema=%s\norigin=%s\n' "$BINDING_SCHEMA" "$origin" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the decision binding for $source"
  fi
  printf 'bound: %s -> %s\n' "$source" "$origin"
}

command_unbind() {
  local source=${1:-}
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  rm -f -- "$(binding_path "$source")"
  printf 'unbound: %s\n' "$source"
}

command_binding() {
  local source=${1:-} origin
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  origin=$(read_binding "$source") || exit 1
  [ -n "$origin" ] || return 1
  printf '%s\n' "$origin"
}

# The durable captain decision one keyed answer records. Pure function of its
# inputs, so the same answer delivered twice is idempotent rather than a
# conflicting decision.
keyed_decision_text() {  # <source> <task-id> <answer> <label>
  printf 'Captain answered this call through %s.\n' "$1"
  printf 'Task: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

legacy_keyed_decision_text() {  # <source> <key> <answer> <label>
  printf 'Captain answered this decision through %s.\n' "$1"
  printf 'Decision key: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

one_line_field() {  # <text>
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177'
}

sanitize_field() {  # <text>
  one_line_field "$1" | cut -c1-512
}

sanitize_reconcile_provenance() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-1024
}

command_answers() {
  local origin='' source='' row rest key answer label mode id show state hold_kind body digest legacy_digest legacy_key
  local recorded_digest recorded_mode occurrence tmp err closed=0 skipped=0 reason release_flag tab=$'\t'
  local resolve_rc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source) shift; source=${1:-} ;;
      --any-origin) origin=$BINDING_ANY ;;
      --*) usage >&2; exit 2 ;;
      *)
        [ -z "$origin" ] || { usage >&2; exit 2; }
        origin=$1
        ;;
    esac
    shift
  done
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    validate_slug legacy-origin "$origin"
  fi
  [ -n "$source" ] || fail "--source provenance is required so the durable decision records where the answer came from"
  source=$(sanitize_field "$source")
  require_tasks_axi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision.XXXXXX") || fail "cannot stage the captain decision"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision-err.XXXXXX") \
    || { rm -f -- "$tmp"; fail "cannot stage the captain decision diagnostics"; }
  while IFS= read -r row; do
    key=${row%%"$tab"*}
    rest=''
    case "$row" in *"$tab"*) rest=${row#*"$tab"} ;; esac
    answer=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) rest=${rest#*"$tab"} ;; *) rest='' ;; esac
    label=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) mode=${rest#*"$tab"} ;; *) mode='' ;; esac
    [ -n "${key:-}" ] || continue
    case "$key" in *[!A-Za-z0-9._-]*) continue ;; esac
    [ "${#key}" -le 128 ] || continue
    answer=$(one_line_field "${answer:-}")
    [ -n "$answer" ] || continue
    # Never cut short: an answer too long to record is refused.
    if [ "$(byte_count "$answer")" -gt "$ANSWER_MAX_BYTES" ]; then
      printf 'skipped: %s (the answer exceeds %s bytes)\n' "$key" "$ANSWER_MAX_BYTES"
      skipped=$((skipped + 1))
      continue
    fi
    label=$(sanitize_field "${label:-}")
    if [ -f "$CONFIG/hold-answer-words" ]; then
      ! is_blank "$label" || label=''
      if [ -z "$label" ] && is_option_selection "$answer"; then
        printf 'skipped: %s (option %s requires its displayed meaning)\n' "$key" "$answer"
        skipped=$((skipped + 1))
        continue
      fi
    fi
    if [ "$answer" = "$RECONCILE_VALUE" ]; then
      printf 'refused: %s (reconcile requests require a bound captured source)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    release_flag=''
    case "${mode:-}" in
      ''|done) : ;;
      release) release_flag=--release ;;
      *)
        printf 'skipped: %s (unknown close mode %s)\n' "$key" "$(sanitize_field "$mode")"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
    if [ "$release_flag" = --release ] && ! release_attended; then
      printf 'refused: %s (%s)\n' "$key" "$RELEASE_AWAY_REASON"
      skipped=$((skipped + 1))
      continue
    fi
    resolve_rc=0
    id=$(resolve_entry "$origin" "$key" 2>"$err") || resolve_rc=$?
    id=${id%% *}
    if [ "$resolve_rc" = 2 ]; then
      reason=$(tr -d '\n' < "$err")
      printf 'skipped: %s (migrated-hold scan refused%s)\n' "$key" "${reason:+: $reason}"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$resolve_rc" -ne 0 ]; then
      # resolve_entry runs in a command substitution, so task_show's exit
      # cannot stop this loop; only its status crosses back. 124 means the
      # backend never answered, which is not the same as an unknown key and
      # must not be spent as a skip.
      [ "$resolve_rc" -ne 124 ] \
        || fail "the backlog backend exceeded its read bound resolving $key"
      printf 'skipped: %s (no captain-held task with that id)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    keyed_decision_text "$source" "$id" "$answer" "$label" > "$tmp" \
      || fail "cannot stage the captain decision for $id"
    digest=$(sha256_text "$(cat "$tmp")")
    legacy_digest=''
    if [ "$id" != "$key" ]; then
      legacy_key=$key
    elif { [ -z "$origin" ] || [ "$origin" = "$BINDING_ANY" ]; } \
      && [ "${id#*-decision-}" != "$id" ]; then
      legacy_key=${id#*-decision-}
    else
      legacy_key=''
    fi
    if [ -n "$legacy_key" ]; then
      legacy_digest=$(sha256_text "$(legacy_keyed_decision_text "$source" "$legacy_key" "$answer" "$label")")
    fi
    task_show "$id" || { printf 'skipped: %s (absent)\n' "$id"; skipped=$((skipped + 1)); continue; }
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    hold_kind=$(show_field_value "$show" hold_kind)
    body=$(show_field "$show" body)
    recorded_digest=$(recorded_decision_digest "$body" || true)
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    if body_has_resolution_record "$body" \
      && { [ "$recorded_digest" = "$digest" ] \
        || { case "$body" in *"Resolution recorded by fm-decision-hold."*) true ;; *) false ;; esac \
          && [ -n "$legacy_digest" ] && [ "$recorded_digest" = "$legacy_digest" ]; }; }; then
      if { [ -z "$release_flag" ] && { [ "$state" = "done" ] || settled_and_open "$show"; } \
          && closed_answer_replay_mode_compatible "$recorded_mode" "$body"; } \
        || { [ "$release_flag" = --release ] && [ "$state" != "done" ] \
          && [ "$hold_kind" != captain ] && [ "$recorded_mode" = released ]; }; then
        occurrence=$(resolution_record_count "$body")
        local replay_decision
        replay_decision=$(newest_recorded_answer "$body")
        case "$recorded_mode" in
          repaired) publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)" "captain answered (repaired; $source)" captain "$replay_decision" ;;
          released) publish_parent_resolution_then_retire "$id" "$occurrence" released "captain released ($source)" captain "$replay_decision" ;;
          *) publish_parent_resolution_then_retire "$id" "$occurrence" answered "captain answered ($source)" captain "$replay_decision" ;;
        esac
        printf 'closed: %s\n' "$id"
        closed=$((closed + 1))
        continue
      fi
    fi
    if [ "$state" = "done" ]; then
      printf 'skipped: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$hold_kind" != captain ]; then
      printf 'skipped: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    # shellcheck disable=SC2086  # release_flag is empty or a single literal flag.
    if "$0" answer "$id" --decision-file "$tmp" --source "$source" $release_flag </dev/null >/dev/null 2>"$err"; then
      # A parent-channel delivery problem is reported on stderr by the answer
      # path even when the close succeeded; keep it visible.
      [ ! -s "$err" ] || cat "$err" >&2
      printf 'closed: %s\n' "$id"
      closed=$((closed + 1))
    else
      reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
      printf 'skipped: %s (%s)\n' "$id" "$reason"
      skipped=$((skipped + 1))
    fi
  done
  rm -f -- "$tmp" "$err"
  printf 'answers: closed=%s skipped=%s\n' "$closed" "$skipped"
  [ "$skipped" -eq 0 ]
}

# --- reconcile: verify latest state, then close with evidence or annotate ----
#
# The semantics are owned by docs/captain-hold-lifecycle.md; this section owns
# the durable record and the two terminal operations that retire it. Nothing
# here closes a captain call on the strength of a reconcile alone: `close`
# demands the evidence that made the call moot, and `note` leaves it open.

RECONCILE_DIR="$STATE/reconcile-requests"
RECONCILE_SCHEMA=fm-reconcile-request.v1
RECONCILE_VALUE=reconcile

reconcile_request_path() { printf '%s/%s.request\n' "$RECONCILE_DIR" "$1"; }

# Idempotent per task: a repeated reconcile keeps the one request and its
# original timestamp, so a re-delivered board answer never resets the clock on
# an obligation that is already open.
reconcile_request_record() {  # <task-id> <provenance>
  local id=$1 source=$2 path tmp
  path=$(reconcile_request_path "$id")
  [ ! -e "$path" ] || return 0
  (umask 077; mkdir -p "$RECONCILE_DIR") || return 1
  [ -d "$RECONCILE_DIR" ] && [ ! -L "$RECONCILE_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$RECONCILE_DIR/.request.XXXXXX") || return 1
  if {
    printf 'schema=%s\n' "$RECONCILE_SCHEMA"
    printf 'task=%s\n' "$id"
    printf 'requested=%s\n' "${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    printf 'source=%s\n' "$(sanitize_reconcile_provenance "$source")"
  } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

reconcile_request_read() {  # <task-id>; sets RECONCILE_REQUESTED/RECONCILE_SOURCE
  local id=$1 path schema task
  path=$(reconcile_request_path "$id")
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$RECONCILE_SCHEMA" ] || fail "reconcile request has an incompatible schema: $path"
  task=$(sed -n 's/^task=//p' "$path" | head -1)
  [ "$task" = "$id" ] || fail "reconcile request names a different task: $path"
  RECONCILE_REQUESTED=$(sed -n 's/^requested=//p' "$path" | head -1)
  RECONCILE_SOURCE=$(sed -n 's/^source=//p' "$path" | head -1)
}

reconcile_request_retire() {  # <task-id>
  rm -f -- "$(reconcile_request_path "$1")" \
    || fail "could not retire the pending reconcile request for $1"
}

publish_parent_resolution_then_retire() {  # <task-id> <occurrence> <note> [settle-reason] [settle-by] [settle-decision]
  local id=$1 occurrence=$2 note=$3 settle_reason=${4:-} settle_by=${5:-} settle_decision=${6:-} request
  request=$(reconcile_request_path "$id")
  publish_parent_hold "$id" "$occurrence" resolved "$note" '' "$settle_reason" "$settle_by" "$settle_decision"
  if [ -e "$request" ] && [ "$PARENT_HOLD_PUBLISHED" != 1 ]; then
    fail "could not publish the answered captain-held task $id to its parent"
  fi
  reconcile_request_retire "$id"
}

command_reconcile_requests() {
  local source_id='' source='' origin row id note provenance show show_status=0 created=0 skipped=0 tab=$'\t'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source-id) shift; source_id=${1:-} ;;
      --source) shift; source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_source_id "$source_id"
  [ -n "$source" ] || fail "--source provenance is required"
  origin=$(read_binding "$source_id") || fail "cannot verify the binding for source $source_id"
  [ -n "$origin" ] || fail "source $source_id is not bound; no reconcile requests were created"
  require_tasks_axi
  while IFS= read -r row; do
    id=${row%%"$tab"*}
    note=''
    case "$row" in *"$tab"*) note=${row#*"$tab"} ;; esac
    [ -n "$id" ] || continue
    case "$id" in
      *[!A-Za-z0-9._-]*) printf 'refused: %s (invalid task id)\n' "$id"; skipped=$((skipped + 1)); continue ;;
    esac
    [ "${#id}" -le 128 ] \
      || { printf 'refused: %s (task id is too long)\n' "$id"; skipped=$((skipped + 1)); continue; }
    acquire_task_control_lock "$id"
    show_status=0
    show=''
    task_show "$id" || show_status=$?
    [ "$show_status" -ne 0 ] || show=$TASK_SHOW_OUTPUT
    if [ "$show_status" -eq 124 ]; then
      fail "the backlog backend exceeded its read bound reading $id"
    fi
    if [ -z "$show" ]; then
      printf 'refused: %s (absent)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field "$show" state)" = "done" ]; then
      printf 'refused: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      printf 'refused: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
    else
      provenance=$source
      [ -z "$note" ] || provenance="$source; captain note: $(sanitize_field "$note")"
      if reconcile_request_record "$id" "$provenance"; then
        printf 'reconcile: %s\n' "$id"
        created=$((created + 1))
      else
        printf 'refused: %s (cannot record the reconcile request)\n' "$id"
        skipped=$((skipped + 1))
      fi
    fi
    release_task_control_lock || fail "cannot release task control for $id"
  done
  printf 'reconcile-requests: created=%s skipped=%s\n' "$created" "$skipped"
  [ "$skipped" -eq 0 ]
}

pr_hold_fingerprint() { # <show-output>
  local links=, word title=''
  local -a words=()
  # The markdown backend shows structured links inside the title, and linking a
  # follow-up PR or a retained report does not change the question.
  IFS=, read -r -a words <<< "$(show_field_value "$1" links)"
  for word in ${words[@]+"${words[@]}"}; do links="$links${word#*:},"; done
  read -r -a words <<< "$(show_field_value "$1" title)"
  for word in ${words[@]+"${words[@]}"}; do
    case "$links" in *",$word,"*) ;; *) title="$title $word" ;; esac
  done
  sha256_text "$(show_field "$1" hold_reason)
$title
$(body_hold_set_timestamp "$(show_field_value "$1" body)")
$(resolution_record_count "$(show_field "$1" body)")"
}

command_pr_policy() {
  local id=${1:-} url=${2:-} event=${3:-} action=${4:-} show dir tmp occurrence fingerprint
  [ "$#" -eq 4 ] || { usage >&2; exit 2; }
  [ -f "$CONFIG/hold-pr-settle" ] || fail 'config/hold-pr-settle is required'
  validate_slug task-id "$id"
  jq -ne --arg url "$url" '$url | test("^https://github[.]com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/pull/[1-9][0-9]*$")' >/dev/null \
    || fail 'pr-policy requires a canonical github.com PR URL'
  case "$event" in merged|closed|terminal) ;; *) fail 'event must be merged, closed, or terminal' ;; esac
  case "$action" in close|release) ;; *) fail 'action must be close or release' ;; esac
  acquire_task_control_lock "$id"
  require_tasks_axi
  command_open "$id" || fail "task $id is not an open captain hold"
  tasks_axi update "$id" --pr "$url" >/dev/null || fail "could not link the PR on $id"
  task_show_or_fail "$id" "task $id disappeared while declaring its PR policy"
  fingerprint=$(pr_hold_fingerprint "$show")
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  dir="$DATA/$id"
  [ ! -L "$dir" ] || fail 'PR policy directory is a symlink'
  mkdir -p "$dir"
  [ ! -L "$dir/hold-pr-policy.json" ] || fail 'PR policy is a symlink'
  [ ! -e "$dir/hold-pr-policy.json" ] || [ -f "$dir/hold-pr-policy.json" ] || fail 'PR policy is not a regular file'
  tmp=$(umask 077; mktemp "$dir/.hold-pr-policy.XXXXXX")
  jq -n --arg task "$id" --arg url "$url" --arg on "$event" --arg action "$action" \
    --arg fingerprint "$fingerprint" --argjson occurrence "$occurrence" \
    '{schema:"fm-hold-pr.v1",task:$task,url:$url,on:$on,action:$action,fingerprint:$fingerprint,occurrence:$occurrence}' > "$tmp"
  mv -f -- "$tmp" "$dir/hold-pr-policy.json"
  printf 'pr-policy: %s %s %s %s\n' "$id" "$url" "$event" "$action"
}

command_settle_pr() {
  local id=${1:-} url=${2:-} policy record show body event action mode occurrence observed fingerprint evidence
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  [ -f "$CONFIG/hold-pr-settle" ] || return 0
  validate_slug task-id "$id"
  policy="$DATA/$id/hold-pr-policy.json"
  [ -f "$policy" ] || return 0
  # An answer can hold this lock for minutes while it waits on the away record;
  # the poll that calls this is cut after 30 seconds, so a busy task defers.
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$id.lock"
  fm_lock_acquire_wait_bounded "$CAPTAIN_CONTROL_LOCK" 1 2>/dev/null || return 0
  CAPTAIN_CONTROL_LOCK_HELD=1
  [ -f "$policy" ] || return 0
  [ ! -L "$DATA/$id" ] && [ ! -L "$policy" ] || fail 'unsafe PR policy path'
  jq -e --arg task "$id" '.schema == "fm-hold-pr.v1" and .task == $task
    and (.on | IN("merged","closed","terminal")) and (.action | IN("close","release"))
    and (.fingerprint | test("^[a-f0-9]{64}$"))
    and (.occurrence | type == "number" and . > 0 and floor == .)' "$policy" >/dev/null \
    || fail "invalid PR settlement policy for $id"
  [ "$(jq -r .url "$policy")" = "$url" ] || return 0
  record="$DATA/$id/contributions.json"
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  jq -L "$SCRIPT_DIR" -e --arg task "$id" 'include "fm-contributions"; valid_record and .task == $task' "$record" >/dev/null \
    || fail "invalid forge evidence for $id"
  evidence=$(jq -c --arg url "$url" '[.records[] | select(.url == $url and .kind == "pr" and .error == null
    and .retired == null and .checked_at != null and (.observation.state | IN("merged","closed")))] | first // empty' "$record")
  [ -n "$evidence" ] || return 0
  event=$(printf '%s' "$evidence" | jq -r .observation.state)
  case "$(jq -r .on "$policy")" in
    "$event"|terminal) ;;
    *)
      rm -f -- "$policy"
      fail "dropped the PR policy for $id: the PR is $event and can no longer reach the declared event; the hold stays open"
      ;;
  esac
  observed=$(printf '%s' "$evidence" | jq -r .checked_at)
  action=$(jq -r .action "$policy")
  if [ "$action" = release ]; then
    release_attended && fm_afk_contract_lock_hold "$STATE" 1 2>/dev/null && release_attended || return 0
  fi
  occurrence=$(jq -r .occurrence "$policy")
  fingerprint=$(jq -r .fingerprint "$policy")
  if [ "$action" = close ]; then mode=forge-closed; else mode=forge-released; fi
  DECISION_TEXT="Forge PR $event: $url
Observed at: $observed
Settlement policy: $(jq -r .on "$policy") -> $action"
  DECISION_DIGEST=$(sha256_text "$DECISION_TEXT")
  RESOLUTION_SOURCE=''
  RESOLUTION_BY=''
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent while settling its PR hold"
  body=$(show_field "$show" body)
  if [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
    && [ "$(recorded_resolution_mode "$body" || true)" = "$mode" ] \
    && [ "$(resolution_record_count "$body")" = "$occurrence" ]; then
    : # Resume an interrupted settlement after its evidence was recorded.
  else
    if [ "$(show_field "$show" state)" = "done" ] || [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      rm -f -- "$policy"
      return 0
    fi
    if [ "$(pr_hold_fingerprint "$show")" != "$fingerprint" ]; then
      rm -f -- "$policy"
      fail "dropped the PR policy for $id: its question changed after the policy was declared; the hold stays open"
    fi
    write_resolution_record "$id" "$mode" "$body"
  fi
  [ "$event" = merged ] || FM_BACKLOG_CLOSE_DISCARDED=1
  if [ "$action" = close ]; then close_answered "$id" 0
  else tasks_axi unhold "$id" >/dev/null; fi
  remove_interrupted_answer_stamp "$id"
  publish_parent_hold "$id" "$occurrence" resolved "PR $event: $url ($action)" '' "PR $event: $url ($action)" pr-settlement "Forge PR $event: $url"
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] || fail "could not publish PR settlement for $id"
  reconcile_request_retire "$id"
  rm -f -- "$policy"
  printf 'pr-settled: %s %s %s %s\n' "$id" "$url" "$event" "$action"
}

command_reconcile() {
  local action=${1:-}
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  case "$action" in
    list)    reconcile_list "$@" ;;
    close)   reconcile_close "$@" ;;
    note)    reconcile_note "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

reconcile_list() {
  local path id count=0
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -d "$RECONCILE_DIR" ] || { printf 'reconcile-requests: 0\n'; return 0; }
  for path in "$RECONCILE_DIR"/*.request; do
    [ -e "$path" ] || continue
    id=${path##*/}; id=${id%.request}
    RECONCILE_REQUESTED=''
    RECONCILE_SOURCE=''
    reconcile_request_read "$id" || continue
    printf '%s\trequested=%s\tsource=%s\n' "$id" "$RECONCILE_REQUESTED" "$RECONCILE_SOURCE"
    count=$((count + 1))
  done
  printf 'reconcile-requests: %s\n' "$count"
}

# The moot outcome. The evidence is what closes the call, and the `reconciled`
# resolution mode plus `Reconciled by:` keep the record under the supervisor's
# name and never as the captain's words. Passing `--by <supervisor>` also lets a
# supervisor initiate a reconcile without a prior board-created request.
# `--release` ends only the question: the work keeps its state, without a hold.
reconcile_close() {
  local id=${1:-} evidence_file='' reconcile_by='' show state hold_kind body occurrence recorded_mode
  local has_request=0 evidence_line='' settle_reason='' recorded_by='' release=0
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --evidence-file) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; evidence_file=${1:-} ;;
      --by) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; shift; reconcile_by=${1:-} ;;
      --release) release=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$evidence_file" ] || fail "--evidence-file is required; a moot call closes on evidence, never on assertion; write what was decided as one short sentence the captain can read"
  if [ -n "$reconcile_by" ]; then
    validate_one_line by "$reconcile_by"
    ! is_blank "$reconcile_by" || fail "--by must not be blank"
    reconcile_by=$(sanitize_field "$reconcile_by")
    if [ "$(printf '%s' "$reconcile_by" | tr '[:upper:]' '[:lower:]')" = captain ]; then
      fail "--by must name a supervisor, never the captain; use answer to record the captain's words"
    fi
  fi
  load_decision "$evidence_file"
  ! is_blank "$DECISION_TEXT" || fail "evidence file must not be blank; write what was decided as one short sentence the captain can read"
  acquire_task_control_lock "$id"
  if reconcile_request_read "$id"; then
    has_request=1
  fi
  if [ "$release" = 1 ]; then
    fm_afk_contract_lock_hold "$STATE" || fail "task $id stays held: the away-posture record is locked"
    release_attended || fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  if [ "$has_request" = 0 ] && [ -z "$reconcile_by" ]; then
    fail "task $id has no pending board-created reconcile request; pass --by <supervisor> to start a supervisor-initiated reconcile with evidence"
  fi
  if [ -z "$reconcile_by" ]; then
    reconcile_by=$(default_supervisor_actor)
  fi
  RESOLUTION_SOURCE=''
  RESOLUTION_BY=$reconcile_by
  evidence_line=$(first_non_empty_line "$DECISION_TEXT")
  settle_reason="reconciled${evidence_line:+: $evidence_line}"
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  occurrence=$(( $(resolution_record_count "$body") + 1 ))
  if [ "$release" = 1 ]; then
    [ "$state" != "done" ] || fail "task $id is already closed; --release cannot reopen it"
    [ "$(show_field_value "$show" kind)" != captain ] \
      || fail "task $id is only a question, so no work would be left; run reconcile close without --release"
  fi
  if [ "$state" = "done" ] \
    || { { settled_and_open "$show" || { [ "$release" = 1 ] && [ "$hold_kind" != captain ]; }; } && [ "$(recorded_resolution_mode "$body" || true)" = reconciled ] \
      && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; }; then
    # An exact retry finishes an interrupted close and stays idempotent; a
    # different evidence text on an already closed call is refused.
    body_has_resolution_record "$body" \
      || fail "task $id is already closed with no resolution record; use answer to record what closed it"
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different resolution; it cannot be reconciled again"
    [ "$(recorded_resolution_mode "$body" || true)" = reconciled ] \
      || fail "task $id was not closed by reconciliation"
    recorded_by=$(recorded_reconciled_by "$body" || true)
    [ -z "$recorded_by" ] || reconcile_by=$recorded_by
    occurrence=$(resolution_record_count "$body")
    remove_interrupted_answer_stamp "$id"
    publish_parent_hold "$id" "$occurrence" resolved reconciled '' "$settle_reason" "$reconcile_by" "$evidence_line"
    [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
      || fail "could not publish the reconciled captain-held task $id to its parent"
    reconcile_request_retire "$id"
    printf 'reconciled: %s\n' "$id"
    return 0
  fi
  [ "$hold_kind" = captain ] \
    || fail "task $id is not held for the captain; there is no captain call to reconcile"
  if body_has_resolution_record "$body" \
    && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$recorded_mode" = reconciled ] \
      || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a reconciliation retry"
    recorded_by=$(recorded_reconciled_by "$body" || true)
    [ -z "$recorded_by" ] || reconcile_by=$recorded_by
    occurrence=$(resolution_record_count "$body")
  else
    write_resolution_record "$id" reconciled "$body"
  fi
  close_answered "$id" "$release" || fail "could not close reconciled captain-held task $id"
  remove_interrupted_answer_stamp "$id"
  task_show_or_fail "$id" "task $id disappeared after closing"
  body_has_resolution_record "$(show_field "$show" body)" \
    || fail "captain-held task $id did not retain its durable resolution record"
  publish_parent_hold "$id" "$occurrence" resolved reconciled '' "$settle_reason" "$reconcile_by" "$evidence_line"
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
    || fail "could not publish the reconciled captain-held task $id to its parent"
  reconcile_request_retire "$id"
  printf 'reconciled: %s\n' "$id"
}

# The still-active outcome. The hold survives, so the call stays the captain's
# and stays on Captain's Call, now carrying what the re-check found.
reconcile_note() {
  local id=${1:-} note_file='' note show body stamp tmp note_digest marker
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note-file) shift; note_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$note_file" ] || fail "--note-file is required; leaving a call open records what the re-check found"
  [ -f "$note_file" ] || fail "note file does not exist: $note_file"
  note=$(cat "$note_file")
  [ -n "$note" ] || fail "note file must not be empty"
  [ "$(printf '%s' "$note" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "note file exceeds 8192 bytes"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  require_tasks_axi
  command_open "$id" \
    || fail "task $id is not an open captain call; a note cannot keep a closed call open"
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  note_digest=$(sha256_text "$note")
  marker="Reconcile request: $RECONCILE_REQUESTED | $RECONCILE_SOURCE | note digest: $note_digest"
  case "$body" in
    *"$marker"*)
      reconcile_request_retire "$id" \
        || fail "could not retire the applied reconcile request for $id"
      command_open "$id" || fail "recording the reconcile note released captain-held task $id"
      quarterdeck_page note "$id"
      printf 'still-open: %s\n' "$id"
      return 0
      ;;
  esac
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-note.XXXXXX") \
    || fail "cannot stage the reconcile note"
  if ! printf '%s\n\nCaptain hold reconciled: %s\n%s\n%s\n' "$body" "$stamp" "$marker" "$note" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the reconcile note for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the reconcile note on $id"
  fi
  rm -f -- "$tmp"
  reconcile_request_retire "$id" \
    || fail "could not retire the applied reconcile request for $id"
  command_open "$id" || fail "recording the reconcile note released captain-held task $id"
  quarterdeck_page note "$id"
  printf 'still-open: %s\n' "$id"
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' entry key status_file open has_meta=0 transfer_rc transfers=() resolved
  local resolved_how attested_by_prefix='' origin_state unrecorded_origin='' tmp
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  if [ "$has_meta" = 1 ]; then
    CAPTAIN_META_LOCK=$(fm_meta_lock_path "$meta") || fail "could not resolve task metadata lock"
    fm_lock_acquire_wait "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=1
    [ -f "$meta" ] || fail "task metadata disappeared while recording completion"
  fi
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with task ids"
      validate_slug task-id "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      resolved=$(verify_entry_durable "$origin" "$entry") || exit $?
      origin_state=${resolved##* }
      resolved=${resolved% *}
      resolved_how=${resolved##* }
      resolved=${resolved%% *}
      if [ "$origin_state" = unrecorded ]; then
        unrecorded_origin="${unrecorded_origin}${unrecorded_origin:+ }$resolved"
      fi
      if [ "$resolved_how" = migrated-prefix ]; then
        attested_by_prefix="${attested_by_prefix}${attested_by_prefix:+ }$entry=$resolved"
      fi
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  open=$(status_open_decisions "$status_file")
  if [ -n "$open" ] && [ -z "$keys" ]; then
    fail "origin $origin still has open captain decisions in its status stream; hold a captain task for what remains, or answer them, before attesting --none"
  fi

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      tmp=$(mktemp "$STATE/.$origin.meta.XXXXXX") \
        || fail "cannot stage the completion record for $origin"
      if ! awk -v keys="$keys" '
          /^(decisions_reviewed|decision_keys)=/ { next }
          /^pr=/ && !done { print "decisions_reviewed=1"; print "decision_keys=" keys; done = 1 }
          { print }
          END { if (!done) { print "decisions_reviewed=1"; print "decision_keys=" keys } }
        ' "$meta" > "$tmp" || ! mv -f -- "$tmp" "$meta"; then
        rm -f -- "$tmp"
        fail "cannot record completion for $origin"
      fi
    fi
    fm_lock_release "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=0

    # Transfer every still-open status decision to the durable captain-held
    # inventory so the live status fold does not duplicate the same Captain's
    # Call item. The transfer lines are this home's own bookkeeping closes,
    # written by the turn that just reviewed the inventory, so they go through
    # ONE guarded self-announced append (bin/fm-wake-lib.sh) and do not wake
    # this same session; an append failure still fails this command loudly.
    if [ -n "$keys" ]; then
      while IFS=$'\t' read -r key _verb _summary; do
        [ -n "$key" ] || continue
        transfers+=("captain-held [key=$key]: tracked by $keys")
      done <<EOF
$open
EOF
      if [ "${#transfers[@]}" -gt 0 ]; then
        transfer_rc=0
        fm_wake_status_append_self_announced "$STATE" "$status_file" "${transfers[@]}" || transfer_rc=$?
        [ "$transfer_rc" -ne 2 ] || fail "cannot append the captain-held transfer for $origin"
      fi
    fi
  fi
  printf 'complete: %s captain-call inventory reviewed%s%s%s\n' "$origin" "${keys:+ ($keys)}" \
    "${attested_by_prefix:+ [attested through the configured prefix: $attested_by_prefix]}" \
    "${unrecorded_origin:+ [no recorded origin on: $unrecorded_origin; not checked against $origin]}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys entry key open resolved
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed captain-call inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      verify_entry_durable "$origin" "$entry" >/dev/null
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(status_open_decisions "$STATE/$origin.status")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    fail "open captain decision $origin/$key is not transferred to the captain-held inventory; re-run complete"
  done <<EOF
$open
EOF
  printf 'verified: %s captain-call inventory\n' "$origin"
}

# --- record divergence ------------------------------------------------------
#
# A captain call can be written down twice, and until now nothing said when
# those two records disagreed. A `resolved [key=...]` line closes the status-log
# fold outright; the structured captain-held task is closed by a SEPARATE act
# (`answer` above). Closing only on the status side therefore looks complete
# there while the durable record still says the captain owes an answer and
# keeps resurfacing it. The defect was never the separation; it was the silence.
#
# `diverged` is a read-only report of that contradiction and nothing else. It
# closes NOTHING. A captain call closed wrongly disappears without review, which
# is strictly worse than the noise this prints, so reconciling a divergence stays
# a human-owned act - and it runs in either direction: record what the captain
# actually said with `answer`, or re-open the status decision when that
# resolution was not the captain's word.
#
# What it flags, and only this: a task that is still open and still carries the
# captain-hold annotations, whose key was closed on the status side by the
# RESOLVE verb. The other closing verb is not a divergence: a `captain-held`
# close is the VERIFIED transfer to that very task, written by command_complete
# only after verifying it, so the structured row staying open behind it is the
# correct state. Neither is a still-open status decision - the OPEN DECISIONS
# fold already owns that one.
#
# Routed work is deliberately irrelevant. When the decision IS the deliverable
# there is nothing to route, so the test is only whether the status side already
# declared this task's key resolved.
# Nor does the report interpret why that resolution exists. A call can turn out
# not to be a captain arbitration at all - a premise can dissolve, or a question
# of fact can prove its first reading wrong - so the report says only that the
# two records disagree and names both reconciliation directions above.
#
# Cost stays flat on a healthy home: one `tasks-axi list`, one key scan per
# status log, and the precise per-key fold only for a key that already names a
# still-open task. If tasks-axi is unavailable or its listing cannot be parsed,
# the guard cannot read the structured record and prints nothing.
#
# Output: one `<task-id>\t<origin>\t<key>\t<title>` line per divergence, in
# status-log then key order; nothing when the two records agree.

# Every still-open task id in this home's backlog, one per line. Only the first
# two comma-separated listing fields are read - both are slugs that precede any
# quoted title - so a title containing commas or quotes cannot shift them.
open_task_ids() {
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  fm_backlog_row_list "$data" 2>/dev/null | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1
      sub(/^ +/, "", id)
      if ($2 != "done") print id
    }
  '
}

# Every key token stated anywhere in a status log. A cheap candidate scan: it
# over-includes tokens that are only prose, and status_key_closing_verb below is
# what actually decides what the stream says about a key.
status_log_key_tokens() {  # <status-file>
  grep -o '\[key=[A-Za-z0-9._-]*\]' "$1" 2>/dev/null |
    sed 's/^\[key=//; s/\]$//' | LC_ALL=C sort -u
}

list_has_line() {  # <newline-separated-list> <value>
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

command_diverged() {
  local ids resolve f origin tokens id keys key show title
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  # Both records must belong to the SAME home or the comparison is meaningless:
  # tasks-axi reads $FM_HOME's backlog, so a state dir pointed somewhere else
  # would report one home's status logs against another home's tasks. Every
  # production caller pairs the two; a mismatch stays silent rather than
  # inventing a cross-home divergence.
  [ "$STATE" = "$FM_HOME/state" ] || return 0
  # A read-only listing on a per-wake path, so it skips the mutation-oriented
  # compatibility floor and its extra probes: a listing this parser cannot read
  # simply yields no candidates and the report stays silent.
  command -v tasks-axi >/dev/null 2>&1 || return 0
  ids=$(open_task_ids) || return 0
  [ -n "$ids" ] || return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    origin=$(basename "$f"); origin=${origin%.status}
    tokens=$(status_log_key_tokens "$f")
    [ -n "$tokens" ] || continue
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      # The keys that could name this task in THIS log: the collapsed identity
      # (the key IS the task id) and, for a pre-collapse row, the legacy derived
      # one this origin would have minted.
      keys=$id
      case "$id" in
        "$origin-decision-"?*) keys="$keys"$'\n'"${id#"$origin-decision-"}" ;;
      esac
      while IFS= read -r key; do
        list_has_line "$tokens" "$key" || continue
        [ "$(status_key_closing_verb "$f" "$key")" = "$resolve" ] || continue
        task_show "$id" || continue
        show=$TASK_SHOW_OUTPUT
        [ "$(show_field "$show" state)" != "done" ] || continue
        [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
        # The title is the only free-text field here, and the report is
        # TAB-separated, so it goes through the same sanitizer every other
        # emitted field uses rather than being trusted to stay one clean line.
        title=$(sanitize_field "$(show_field_value "$show" title)")
        printf '%s\t%s\t%s\t%s\n' "$id" "$origin" "$key" "$title"
        break
      done <<INNER
$keys
INNER
    done <<EOF
$ids
EOF
  done
}

# Still an open captain call? Exit 0 yes, 1 no, 2 cannot tell (see the header).
# A row this home does not carry is 3 when the caller requests the distinction,
# and so is a home with no backlog file at all, because a backlog that does not
# exist holds nothing. Every read failure over a record that DOES exist is a 2,
# printed to stderr, because a mechanical closer must never read "cannot tell"
# as permission to close.
command_open() {  # <task-id> [--identity] [--distinguish-absent]
  local id='' identity=0 distinguish_absent=0 data state root file backend show shown_body
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --identity) identity=1 ;;
      --distinguish-absent) distinguish_absent=1 ;;
      -*) usage >&2; exit 2 ;;
      *)
        [ -z "$id" ] || { usage >&2; exit 2; }
        id=$1
        ;;
    esac
    shift
  done
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  data=$(fm_backlog_data_absolute "$DATA") \
    || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2; exit 2; }
  root=$(fm_backlog_root "$data") \
    || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
  if ! backend=$(fm_tasks_axi_backend_resolve "$root"); then
    exit 2
  fi
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") \
      || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      # No backlog file at all: this home records no captain calls, so the task
      # is absent from it rather than held. A record that EXISTS but cannot be
      # read is a different state and still leaves by the exit 2 paths below,
      # because that one may hide a live hold.
      [ "$distinguish_absent" = 0 ] || return 3
      return 1
    fi
  fi
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; exit 2; }
  if fm_backlog_row_probe "$data" "$id"; then
    state=${FM_BACKLOG_ROW_STATE%% *}
    if [ "$state" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      if [ "$identity" -eq 1 ]; then
        task_show "$id" || {
          printf 'fm-captain-hold: captain call %s is open but its record could not be read\n' "$id" >&2
          exit 2
        }
        show=$TASK_SHOW_OUTPUT
        shown_body=$(show_field "$show" body)
        printf '%s#%s\n' \
          "$(body_hold_set_timestamp "$(decode_shown_value "$shown_body")")" \
          "$(resolution_record_count "$shown_body")"
      fi
      return 0
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    [ "$distinguish_absent" = 0 ] || return 3
    return 1
  fi
  printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
  exit 2
}

command_answered_with() {  # <task-id> <text>
  local id=${1:-} text=${2:-} rc=0 body record digest mode source label
  [ "$#" -eq 2 ] && [ -n "$text" ] || { usage >&2; exit 2; }
  (command_open "$id" --distinguish-absent) || rc=$?
  case "$rc" in
    0) return 1 ;;
    1) task_show "$id" || exit 2 ;;
    3)
      rc=0
      task_show_archived "$id" || rc=$?
      [ "$rc" -ne 124 ] || exit 2
      [ "$rc" -eq 0 ] || return 1
      ;;
    *) exit 2 ;;
  esac
  body=$(show_field_value "$TASK_SHOW_OUTPUT" body) || exit 2
  # The newest record's own fields, which end at its first blank line.
  record=$(printf '%s\n' "$body" | awk '
    !found && /^Resolution recorded by fm-(captain|decision)-hold[.]$/ { found = 1; next }
    found && !NF { exit }
    found { print }')
  digest=$(printf '%s\n' "$record" | sed -n 's/^Decision digest: //p' | head -1)
  mode=$(printf '%s\n' "$record" | sed -n 's/^Resolution mode: //p' | head -1)
  source=$(printf '%s\n' "$record" | sed -n 's/^Answer source: //p' | head -1)
  case "$mode" in
    answered|released|repaired) ;;
    parked) [ "$text" = --any ] || return 1 ;;
    reconciled|superseded|forge-closed|forge-released) [ "$text" = --closed-unanswered ]; return ;;
    *) return 1 ;;
  esac
  [ -n "$digest" ] && [ -n "$source" ] || return 1
  [ "$text" != --any ] || return 0
  [ "$digest" != "$(sha256_text "$text")" ] || return 0
  for label in '' "$text"; do
    [ "$digest" != "$(sha256_text "$(keyed_decision_text "$source" "$id" "$text" "$label")")" ] || return 0
  done
  return 1
}

command_ready() {  # <task-id>
  local id=${1:-} show body needs options recommend missing=''
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug task-id "$id"
  require_tasks_axi
  task_show_or_fail "$id" "there is no task $id; record the question first with hold"
  # From its date on, tasks-axi calls a put-off call "held: no"; it is still open.
  [ "$(show_field "$show" state)" != "done" ] && [ "$(show_field_value "$show" hold_kind)" = captain ] \
    || fail "task $id is not an open captain call; record the question first with hold"
  body=$(show_field_value "$show" body \
    | awk '/^Resolution recorded by fm-(captain|decision)-hold[.]$/ { exit } { print }')
  needs=$(printf '%s\n' "$body" | sed -n 's/^Captain hold needs: //p' | head -1)
  options=$(printf '%s\n' "$body" | sed -n 's/^Captain hold options: //p' | head -1)
  recommend=$(printf '%s\n' "$body" | sed -n 's/^Recommendation: //p' | head -1)
  missing=$(hold_shape_missing "$needs" "$options" "$recommend")
  [ -z "$missing" ] || fail "captain call $id needs $missing; repeat its hold with them"
}

case "${1:-}" in
  hold) shift; command_hold "$@" ;;
  mask) command_mask ;;
  ready) shift; command_ready "$@" ;;
  answer) shift; command_answer "$@" ;;
  reopen) shift; command_reopen "$@" ;;
  supersede) shift; command_supersede "$@" ;;
  comment) shift; command_comment "$@" ;;
  defer) shift; command_defer "$@" ;;
  pause) shift; command_pause "$@" ;;
  park) shift; command_park "$@" ;;
  answers) shift; command_answers "$@" ;;
  reconcile-requests) shift; command_reconcile_requests "$@" ;;
  bind) shift; command_bind "$@" ;;
  unbind) shift; command_unbind "$@" ;;
  binding) shift; command_binding "$@" ;;
  complete) shift; command_complete "$@" ;;
  verify) shift; command_verify "$@" ;;
  open) shift; command_open "$@" ;;
  answered-with) shift; command_answered_with "$@" ;;
  diverged) shift; command_diverged "$@" ;;
  reconcile) shift; command_reconcile "$@" ;;
  pr-policy) shift; command_pr_policy "$@" ;;
  settle-pr) shift; command_settle_pr "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
