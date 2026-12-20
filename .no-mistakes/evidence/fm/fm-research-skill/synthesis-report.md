# demo ticket queue: synthesis report (stage 2)

Task: `demo-synth-k2`. Snapshot: `/mnt/scratch/trlab.Z76eEu/live/home/projects/demo` at `f44c194046cafd74725aa2c81a6ff8c3962d588e` (branch `main`, the only ref), 2026-12-19.
Inputs: stage 1 gathering in `inputs/demo-gather-k1/` (report.md, facts.tsv, settings.tsv). I did not re-run `gather.py`; every spot-check below is an independent read-only command (grep, `git -C`, a short inline Python) against the project.
No project code, settings or tickets were changed. Cost: this one agent context, about 4 tool calls of spot-checking, subscription quota; no subagents, no metered spend.

## Answer in brief

- The queue shows 252 open tickets. **155 are open with no fix evidence at all.** The other **97 have a `fix: resolve T-NNN` commit, but every one of those commits adds only a comment line** (`// patch for T-NNN`) to `src/fixes.js`. No executable code exists anywhere in the repository.
- So "really still open" is **155 if you accept the commit claims, 252 if you require evidence in code**. The true number is between those bounds and cannot be narrowed from this repository.
- The 168 closed tickets have no commit or code trace. Their closure is a label only.
- Prod and staging differ on all three triage settings. No code in this repository reads any of them.
- The queue is "inflated" mainly because fix commits never flip ticket status (prod auto-close is off by a standing ruling, and nobody closed them by hand), plus 199 open tickets older than 90 days.

## Spot-check table

| figure_id | gathered_value | spot_check_value | result |
|---|---|---|---|
| F01 ticket files | 420 | 420 (`ls tickets \| wc -l`) | match |
| F02 status open | 252 | 252 (`grep -l '^status: *open' tickets/*.md`) | match |
| F03 status closed | 168 | 168 (same, `closed`) | match |
| F04 open with fix commit and marker | 97 | 97: commit subjects `fix: resolve T-NNN` = 97 unique ids; ids in `src/fixes.js` identical set; all 97 have status open (`comm`) | match |
| F05 open with no evidence | 155 | 155 (open minus fixed, `comm -13`) | match |
| F06 closed with no evidence | 168 | 168 (fixed ∩ not-open = 0) | match |
| F07 closed with fix commit | 0 | 0 | match |
| F08 comment-only fix commits | 97 | 98 commits = 1 seed + 97 fixes; `src/fixes.js` 97 lines, 0 lines not matching `^// patch for T-[0-9]*$`; diffs of f44c194 (T-046), b741836 (T-078), 5c16bc8 (T-096) read: each is exactly `+// patch for T-NNN`, 1 file, 1 insertion | match |
| F09 reverts / removed lines | 0 | 0 deletions across all commits (`git log --numstat`) | match |
| F10 settings differing | 3 of 3 | `config/prod.env`: AUTO_CLOSE_ON_FIX=off, TRIAGE_BOT=on, STALE_DAYS=90; `config/staging.env`: AUTO_CLOSE_ON_FIX=on, STALE_DAYS=30 (no TRIAGE_BOT) | match |
| F11 settings read by src | 0 of 3 | `grep -rnE 'AUTO_CLOSE\|STALE_DAYS\|TRIAGE_BOT'` outside `config/` hits only `DECISIONS.md:3`; `src/` holds one file, `fixes.js` | match |
| Rulings | 2 rulings, `DECISIONS.md:2-3` | `cat -n DECISIONS.md`: same two lines, 3-line file | match |
| New: open ticket age | not computed in stage 1 | `created` range 21–352 days before snapshot; open tickets >30 d: 245 of 252; >90 d: 199 of 252 (82 fix-claimed, 117 unfixed) | new measured figure |

Other checks: the seed commit adds 423 files (420 tickets, DECISIONS.md, 2 config files); `src/fixes.js` first appears with the fix commits. All commits are dated 2026-12-19.

## Not verified

- **Whether any of the 97 claimed fixes changed real behaviour.** No code or test exists to run. The fix may live in another repository, or not exist. This is the largest uncertainty.
- **Whether the 168 closed tickets were legitimately closed.** No trace in history.
- **Whether something outside this repository reads `config/*.env`** (a triage bot, CI job, deployment). Not in scope; no external tracker, runtime or GitHub data was examined.
- **Which tickets belong to prod versus staging.** Frontmatter has no environment field, so I cannot say which settings govern which ticket.
- **Semantic duplicates.** Bodies are templated (`<area> problem number N.`); stage 1 found no identical bodies; I did not re-check.
- Sample file `sample-tickets.tsv` and per-ticket `tickets.tsv` were taken as consistent with the full counts, which I re-derived independently instead.
- No outside sources were used, so there are no outside URLs to verify.

## Open versus fixed

Measured, at f44c194:

| bucket | count | meaning |
|---|---|---|
| open, no evidence | 155 | genuinely open as far as the repository shows |
| open, fix claimed in commit (comment-only) | 97 | status never updated after the "fix"; fix not provable |
| closed, no evidence | 168 | closed by label only |

Range for "really still open": **155 (lower bound, trust commit messages) to 252 (upper bound, require code)**. No sampled estimate is needed; both bounds are full counts.
Heuristic, not measured: the commits look like markers for work done elsewhere. If that is true, the queue is overstated by about 97 tickets (38% of the open count).

## Prod versus staging triage settings

| setting | prod | staging | ruling |
|---|---|---|---|
| AUTO_CLOSE_ON_FIX | off | on | prod must stay off (`DECISIONS.md:2`, 2026-05-02) |
| STALE_DAYS | 90 | 30 | prod stays 90 (`DECISIONS.md:3`, 2026-08-14) |
| TRIAGE_BOT | on | absent | none |

Effect, if an outside consumer honours them: staging would auto-close the 97 fix-claimed tickets and flag 245 open tickets as stale; prod closes nothing automatically and flags 199. Inside this repository the settings do nothing.
Staging values are not covered by any ruling. Staging lacks TRIAGE_BOT, so staging is not a faithful rehearsal of prod triage.

## Recommendations, checked against rulings

1. **Do not enable auto-close or lower STALE_DAYS in prod.** Both would reverse standing rulings, and the evidence does not justify that: the fixes are not provable. No proposal here reverses a ruling.
2. **Have a human bulk-review the 97 fix-claimed open tickets** and close those the owner accepts. This uses the queue's own evidence and respects "prod tickets are closed only by a human". A generated list is trivial: `git -C <repo> log --format=%s | grep -o 'T-[0-9]*'`.
3. **Make future fix commits carry real code or a link to it,** so "fixed" is provable. Comment-only markers in `src/fixes.js` should stop.
4. **Record the environment on each ticket** (for example an `env:` frontmatter field), so the right triage settings can be applied.
5. **Find the consumer of `config/*.env`** or delete the settings as dead config. Today no code reads them.
6. **Decide what staging is for.** If it rehearses prod, align it (add TRIAGE_BOT=on; consider AUTO_CLOSE_ON_FIX=off, STALE_DAYS=90). If it is a deliberate testbed for auto-close, record that as a ruling.
7. Triage the 199 open tickets older than 90 days by hand, oldest first; the 117 of these with no fix claim are the real backlog core.

## Action split

### Ready under existing authority (no new ruling needed; still needs a ship task, since this scout may not change the project)

- Produce the 97-ticket review list and the 199 stale-ticket list (read-only, done in this report's commands).
- Add a note to the contributing docs that fix commits must contain the change or a link (process, not settings). Low risk; owner may still want a look.

### Decisions for the owner

**D1. Treat the 97 comment-only fixes as fixed?**
- A: Accept them; a human closes all 97 in one reviewed batch. Queue drops to 155 open.
- B: Spot-verify a sample against wherever the real code lives, then batch-close.
- C: Reject them; leave open until a real fix is shown.
- Recommendation: **B**. A is fast but closes 97 tickets on claims with no code. C keeps the inflation.

**D2. What should staging triage settings be?**
- A: Mirror prod (AUTO_CLOSE_ON_FIX=off, STALE_DAYS=90, TRIAGE_BOT=on).
- B: Keep staging as an auto-close testbed, but add TRIAGE_BOT=on and record the purpose in DECISIONS.md.
- C: Leave as is.
- Recommendation: **B** if any consumer reads the settings; otherwise first settle D3.

**D3. The settings are read by nothing in this repository. Keep or remove?**
- A: Find the outside consumer and document it beside `config/`.
- B: Remove the settings as dead config (the rulings would then govern only a future consumer).
- Recommendation: **A**. Deleting settings named in standing rulings, without knowing the consumer, is risky.

## Evidence commands (all read-only)

```sh
P=/mnt/scratch/trlab.Z76eEu/live/home/projects/demo
git -C $P rev-parse HEAD; git -C $P rev-list --count HEAD
grep -l '^status: *open' $P/tickets/*.md | wc -l      # 252
grep -l '^status: *closed' $P/tickets/*.md | wc -l    # 168
git -C $P log --format=%s | grep -c '^fix: resolve T-' # 97
grep -vc '^// patch for T-[0-9]*$' $P/src/fixes.js     # 0
git -C $P show f44c194 b741836 5c16bc8                 # each: +// patch for T-NNN
git -C $P log --numstat                                # 0 deletions
cat $P/config/prod.env $P/config/staging.env; cat -n $P/DECISIONS.md
grep -rnE 'AUTO_CLOSE|STALE_DAYS|TRIAGE_BOT' $P --exclude-dir=.git
```

Ticket ages came from a short inline Python over `created:` frontmatter, snapshot date 2026-12-19.
