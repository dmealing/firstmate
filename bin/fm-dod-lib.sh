#!/usr/bin/env bash
# Single owner of a ship task's mode-specific "Definition of done" block and of
# the named-head reachability gate that accepts a ship `done:` claim.
# Sourced by bin/fm-brief.sh, which renders it into a generated ship brief, and by
# bin/fm-promote.sh, which renders it into the ship instructions a promoted scout
# receives. Both paths must hand the worker the same contract: a promoted
# no-mistakes worker that never received the ask-user escalation rule or the
# `--yes` ban is the exact delivery hole this single owner exists to close.
# fm_dod_block <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>]
# prints the block on stdout with no trailing blank line. The caller validates the
# mode; an unknown mode is refused rather than silently rendered as the pipeline
# contract.
# For local-only tasks, the first accepted done head is latched as exactly one
# local_done_head= full commit id in the live task metadata. Observing done again
# never changes that identity. Revised work needs a new task/approval record.
# The optional third argument is the task's full ship-branch name (a project's
# registered prefix may replace the legacy `fm/` one); it defaults to `fm/<task-id>`
# and is the immutable task branch rendered in every delivery contract.
# The optional fifth argument is the task's base branch from bin/fm-brief.sh
# --base-branch; empty means the repository default. A named base is the branch
# the worker starts from and never pushes to: a pull-request mode targets it
# with the pull request, and local-only lands by fast-forwarding that branch in
# the project's local copy (bin/fm-merge-local.sh), never the branch the clone's
# origin/HEAD record names. fm_base_branch_valid refuses it only on a forge.
# The optional seventh argument is the task's PR-text posture, auto|manual,
# defaulting to auto: `manual` is bin/fm-brief.sh --pr manual, the registry's
# `pr=manual` token (bin/fm-project-mode.sh owns what the binding means). It
# renders a no-mistakes block whose worker writes the PR title and body itself,
# and appends " pr=manual" to the Delivery contract line, which bin/fm-spawn.sh
# checks against the registry like the forge. fm_pr_text_valid refuses it on any
# other mode or forge.
# The optional sixth argument is the task's recorded upstream consent for a
# firstmate-repository contribution (bin/fm-role-lib.sh owns the boundary): a
# captain-approved <host>/<owner>/<repo> publication scope for this one task,
# rendered as an `upstream-consent=<scope>` suffix token on the Delivery
# contract line so brief, spawn record, and worker instructions agree.
# The optional eighth argument is the issue the task fixes, from bin/fm-brief.sh
# --closes: an explicit positive number, never inferred from the task id, title,
# or branch. It renders a `closes=<n>` suffix token on the Delivery contract line
# and tells the worker to pass `--closes <n>` on every `no-mistakes axi run` that
# starts a run, because a run started without it drops the reference; under
# pr=manual, which skips the pr step that `--closes` cannot combine with, it
# names only the plain `Closes #<n>` line the worker writes into the PR body it
# owns. Empty renders nothing, so a brief without one is unchanged.
# fm_closes_valid refuses it outside a no-mistakes ship on no forge binding.
# Callers of the gate are bin/fm-crew-state.sh (current-state done),
# bin/fm-pr-check.sh (PR registration), and bin/fm-inactive-reconcile.sh
# (secondmate ledger-first publish of a child done). A ship `done:` is not
# accepted while the named head exists only in the worker's disposable copy.
# Only PR registration, including the merge-time re-record bin/fm-pr-merge.sh
# makes through it, refreshes remote-tracking refs before it refuses
# (fm_dod_named_head_reachable_outside_worktree); the other callers read the
# refs as that refresh left them.
# The check tests that head, not whether some branch moved. In no-mistakes
# mode the pre-validation `done: {summary}` is the pipeline handoff and is
# not gated; only the later CI-ready `done: PR <url> checks green` is, or on a
# Gerrit project the later `done: PR <change url> published for review`. The
# named head is the worker copy's HEAD, except that a done naming the task's
# recorded pr= passes when the forge holds that head: a forge-reported
# pr_head= in no-mistakes mode, or a recorded merge
# (state/<id>.pr-poll-merge-notified). A push to Gerrit's refs/for/ leaves no
# ref a fetch can see, so a done naming a Gerrit change skips the remote-tracking
# reachability test entirely: it passes when that change is already the task's
# recorded pr=, which bin/fm-pr-check.sh writes only after this gate accepted it
# at arming, and otherwise only when a live read shows the change's current
# patch set carrying the worker copy's HEAD tree. A published-for-review report
# whose URL is not a canonical Gerrit change is refused outright. A squash is a new commit on the
# server's base, so the tree rather than the commit is what names the published
# content. In no-mistakes mode that live read is preceded by
# fm_dod_nm_custody_returned: a copy that publishes before recovering the
# pipeline's fix commits agrees with its own unfixed patch set, so the copy must
# also hold the result of a passed run. These live reads are the one check at the ready
# decision; a later rebase or patch set on the server does not revoke an armed
# task's done. Teardown's landed-work test remains the complete discard gate.
# The block opens with the fixed machine-readable "Delivery contract: mode=<mode>"
# line that bin/fm-spawn.sh checks a ship brief against; a forge=gerrit block
# appends " forge=gerrit shape=squash" to that line, and a forge=forgejo or
# forge=external block appends " forge=forgejo" or " forge=external". The "Ship branch: <branch>"
# line under it is machine-readable the same way: bin/fm-spawn.sh refuses a ship
# whose spawn-selected branch disagrees with it.
# forge is none|gerrit|forgejo|external and defaults to none;
# bin/fm-project-mode.sh's header owns what the registry binding means, and this
# file owns what each forge changes for a WORKER (docs/gerrit-forge-integration.md
# is the gerrit design and docs/external-review-forge.md the external one). In
# the Definition of done, forgejo changes only the CLI a direct-PR worker opens
# its pull request with: tea instead of gh-axi. A forge composes with
# the two modes that publish and is refused on local-only, which publishes
# nothing. On gerrit the worker publishes one squashed change with
# `gerrit-axi publish --squash` instead of opening a pull request: direct-PR does
# that straight away, and no-mistakes first runs the pipeline with its three
# forge-facing steps skipped and recovers the pipeline's own fix commits into its
# branch, because a passed run whose fixes stayed in the gate looks exactly like
# one whose fixes arrived and publishing it ships the unfixed code. Either mode's
# ready report is `done: PR <change url> published for review`; under
# no-mistakes a `note:` line listing each pipeline finding and its fix comes
# first, because the squash's description never shows the fix commits. A stack of
# changes is refused until it can be watched by its membership pinned when its
# watch is armed, because the merge poll watches one change. No contract here
# lets a worker submit, vote on, or abandon a change.
# On external a review tool uploads its own snapshot of the worker's commits,
# so the worker never pushes to publish: forge=external ships direct-PR only,
# its first rule forbids any push to the shared origin and any push of a
# task-prefixed branch, and its Definition of done appends the home's review
# tool instructions (config/external-review.md, read through
# bin/fm-external-review-lib.sh) verbatim. Its ready report is
# `done: review <url> uploaded for review`, accepted on the URL alone, or, when
# spawn recorded a personal backup remote, only once HEAD is on that remote's
# backup namespace.
# The two PR-based blocks require a non-draft pull request before the done
# report, read back from the forge; a lane that deliberately holds a draft
# declares a paused wait instead. bin/fm-pr-check.sh refuses to arm merge
# monitoring on a draft through the same reading bin/fm-pr-merge.sh uses.
# The no-mistakes block asks for no standing pre-gate /code-review or /simplify:
# the pipeline's own review covers every change, and a standing pass before it
# spent a full-context review per task. A host that installs a pre-gate triage
# command (nm-triage) names the extra pass a given change needs, if any.
# fm_nm_triage_verdict_block owns the pre-handoff `no-mistakes axi triage`
# verdict rule shared by the standard PR and pr=manual no-mistakes blocks.
# It states first the exception for a repository whose workflow under
# `.github/workflows` uses `require-no-mistakes`: the standard block always runs
# a full pipeline there (except `verdict: stop`), and the pr=manual block starts
# no run and escalates, because the pipeline writes no PR body under pr=manual.
# Before acting on `verdict: go` or `verdict: stop`, it instructs the worker to
# run `bin/fm-gate-skip.sh check` for home-opted-in small, safe changes rather
# than judging line counts itself.
# Otherwise workers obey triage's `verdict:` line with no size limit of their
# own, run local tests and follow triage's printed run command on `verdict: go`,
# escalate on `verdict: stop`, fall back to the existing flow on
# error/unrecognised verdict, and skip the gate on `verdict: skip` to push and
# open a green PR reported as `done: PR <url> checks green`. Gerrit, direct-PR,
# local-only, and external blocks do not call it and render unchanged.
# The backgrounded drive call runs with a long --wait and the worker acts only
# on its return, because each poll in between resends the worker's whole context.
# This file is the one owner of the no-mistakes `--intent` contract and of the
# public-target publishing privacy contract shared across no-mistakes (standard,
# pr=manual, and triage `verdict: skip`), direct-PR, gerrit, and external.
# On a private repository, `--intent` carries only the brief's
# `## Captain's intent` subsection plus later captain words verbatim, never
# `## Firstmate spec` and never the worker's own tradeoffs.
# Author the subsection body and later relays as the actual words, without
# adding speaker labels or direct address: the heading supplies provenance and
# is not part of --intent. A legacy mixed Task instead marks each captain line
# with `[captain] `; the selector returns its words, not that metadata prefix.
# That selector skips fenced blocks and indented examples like the heading
# reader, so a quoted `Captain:` sample is never authorized intent.
# Previously stored speaker labels remain readable for compatibility only.
# Never scrub literal examples or other content the captain actually supplied.
# The string passed must be self-sufficient - it plus the codebase reconstructs
# roughly the same specification - so a report, decision, or PR the intent
# refers to is written into it as substance, never left as a pointer.
# On a public repository or when target visibility cannot be established, the
# brief's `## Captain's intent` stays word for word because it is private, while
# everything published or passed to the pipeline - the task intent file, commit
# messages, and the PR, change, or review title and description - is written as
# a paraphrase that keeps every requirement and boundary without repeating the
# captain's sentences or identifying the machine, account name, home-directory
# paths, or private-list values. The worker runs
# bin/fm-public-privacy-check.sh before anything is pushed, uploaded, published,
# or passed to a run, and rewrites text or rewords unpublished local commits
# (never pushed commits) until clean. A no-mistakes run there never publishes:
# it skips `push`, `pr`, and `ci`, and the worker recovers the run's commits,
# checks them, then pushes and writes the PR itself. A public target whose
# workflow requires the pipeline's attestation stops with `needs-decision`.
# bin/fm-brief.sh scaffolds those two `# Task` subsections; bin/fm-spawn.sh and
# bin/fm-promote.sh refuse leftover `{TASK}` / `{FIRSTMATE_SPEC}` placeholders
# and a `## Captain's intent` line opening with a Captain label or address
# through the helpers below. Other mentions of `--intent` point here rather than
# restating the rule.
# Every heredoc here stays outside a command substitution: `VAR=$(cat <<EOF ...)`
# breaks parsing of the whole file on Bash 3.2 (tests/fm-brief.test.sh).
# fm_brief_worker_role owns the ship/scout role scope. bin/fm-spawn.sh is its one
# emitter, supplying it first in every ship/scout launch brief and never to a
# secondmate charter. It names the one task-owned steering inbox without
# relaxing isolation from every other home's endpoint namespace. Like
# fm_brief_intent_overlay it is a distinctly titled launch section that states
# its own precedence, so a brief or project instruction that authors a
# conflicting role is superseded rather than duplicated.
# The code root argument is the Firstmate checkout that holds
# .agents/skills/firstmate-coding-guidelines/SKILL.md. A worker in a Firstmate
# worktree loads that skill by name from its own checkout. A worker whose
# session does not register the skill, such as one in another project's
# worktree, cannot, so the role also names the file as the fallback to read;
# the Claude launch grants the skills directory that holds it.
# fm_ship_rule_one owns the mode-specific first ship safety rule shared by an
# ordinary ship brief and the durable contract written during scout promotion.
# It takes the same optional trailing forge argument, because the rule that keeps
# a worker off a remote is exactly the rule that changes when the forge does.

# shellcheck source=bin/fm-pr-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-external-review-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-external-review-lib.sh"

fm_brief_worker_role() {  # <state-dir> <task-id> <code-root>
  local state=$1 task_id=$2 root=$3
  cat <<'EOF'
# Current worker role contract
You are a crewmate: an autonomous worker agent managed by firstmate.
This section establishes your current identity before every project or task instruction below and supersedes any conflicting role identity in those instructions.
Do the assigned work yourself and report only to firstmate; do not adopt a firstmate or secondmate supervisor identity, delegate the task, run fleet supervision, or address the captain.
EOF
  printf "Your steering inbox is \`%s/%s.inbox\`; this exact path belongs to your current task even when it is outside the worktree or under the supervising firstmate home, so read and acknowledge its messages and do not reject it as another home's state.\n" "$state" "$task_id"
  cat <<'EOF'
Never inspect or change any other home's endpoint namespace; this authorization is limited to the exact task paths named by this brief.
When this task works on Firstmate itself, the repository root `AGENTS.md` (also imported by `CLAUDE.md`) is project content and the supervisor contract for the firstmate managing you: follow this brief instead of that supervisor contract.
Project instructions still govern the work wherever they do not conflict with this worker identity, including `CONTRIBUTING.md` and `firstmate-coding-guidelines` for Firstmate changes.
EOF
  printf "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`%s/.agents/skills/firstmate-coding-guidelines/SKILL.md\` instead.\n" "$root"
}

# Return 0 when <mode> is one of the two publishing modes, whose Definition of
# done below publishes the task for review: a pull request, or on a
# forge=gerrit project a change. local-only publishes nothing, and a scout
# records no mode. A home that opts in with config/spawn-base-primary-checkout
# reads it in bin/fm-spawn.sh, bin/fm-promote.sh, and fm_review_base below:
# published work must start from, and be reviewed against, origin's tip rather
# than a local branch carrying commits origin has never received.
fm_mode_publishes() {  # <mode>
  case "$1" in
    no-mistakes|direct-PR) return 0 ;;
  esac
  return 1
}

# Print the anchor a remote-backed task's branch is compared against, for
# bin/fm-review-diff.sh, whose header owns the rule, and bin/fm-fleet-read.sh.
fm_review_base() {  # <worktree> <base> <compare-ref> <mode> <recorded-base> <config-dir>
  local wt=$1 base=$2 compare=$3 mode=$4 recorded=$5 config=$6
  local local_rev origin_rev compare_rev mb_local mb_origin
  if [ ! -e "$config/spawn-base-primary-checkout" ] \
    || { [ -n "$recorded" ] && [ "$mode" != local-only ]; } \
    || fm_mode_publishes "$mode"; then
    printf '%s' "origin/$base"
    return 0
  fi
  local_rev=$(git -C "$wt" rev-parse --verify --quiet "refs/heads/$base^{commit}" 2>/dev/null || true)
  if [ -z "$local_rev" ]; then
    printf '%s' "origin/$base"
    return 0
  fi
  origin_rev=$(git -C "$wt" rev-parse --verify --quiet "refs/remotes/origin/$base^{commit}" 2>/dev/null || true)
  compare_rev=$(git -C "$wt" rev-parse --verify --quiet "$compare^{commit}" 2>/dev/null || true)
  mb_local=$(git -C "$wt" merge-base "$local_rev" "$compare" 2>/dev/null || true)
  mb_origin=
  [ -z "$origin_rev" ] || mb_origin=$(git -C "$wt" merge-base "$origin_rev" "$compare" 2>/dev/null || true)
  if [ -n "$mb_local" ] && [ "$mb_local" = "$compare_rev" ]; then
    echo "note: $base already contains $compare, so there is nothing left to review against it" >&2
  fi
  if [ -z "$mb_origin" ] || [ "$mb_local" = "$mb_origin" ] \
    || { [ -n "$mb_local" ] && git -C "$wt" merge-base --is-ancestor "$mb_origin" "$mb_local" 2>/dev/null; }; then
    printf '%s' "refs/heads/$base"
    return 0
  fi
  if [ -z "$mb_local" ] || git -C "$wt" merge-base --is-ancestor "$mb_local" "$mb_origin" 2>/dev/null; then
    printf '%s' "origin/$base"
    return 0
  fi
  echo "note: $base and origin/$base meet $compare at unrelated commits, so neither is the tighter anchor; anchoring on $base" >&2
  printf '%s' "refs/heads/$base"
}

# Closed-set gate shared by every forge-aware renderer and bin/fm-brief.sh, so a
# caller cannot reach a half-rendered contract. local-only is refused rather than
# rendered with an inert annotation: it publishes nothing, and its landing
# fast-forwards local main with content the review server has never seen.
# forge=external also refuses no-mistakes, because the pipeline's push, pr, and
# ci steps would push to the shared origin.
fm_forge_valid_for_mode() {  # <forge> <mode> <caller>
  local forge=$1 mode=$2 caller=$3
  case "$forge" in
    none|gerrit|forgejo|external) ;;
    *)
      echo "error: $caller: unknown forge '$forge' (expected none, gerrit, forgejo, or external)" >&2
      return 1 ;;
  esac
  if [ "$forge" != none ] && [ "$mode" = local-only ]; then
    echo "error: $caller: forge=$forge cannot ship mode=local-only - that mode publishes nothing, so a forge has no meaning there, and its landing would fast-forward local main with content the review server has never seen; ship no-mistakes or direct-PR, which publish through the forge" >&2
    return 1
  fi
  if [ "$forge" = external ] && [ "$mode" != direct-PR ]; then
    echo "error: $caller: forge=external ships direct-PR only for now; the pipeline's push, pr, and ci steps would push to the shared origin" >&2
    return 1
  fi
  return 0
}

# Closed-set gate for the PR-text posture, shared like fm_forge_valid_for_mode.
# Only a no-mistakes ship takes manual: direct-PR already leaves the text to the
# worker and local-only opens no PR. A bound forge is refused too: gerrit has no
# pull request to describe, external uploads through a review tool, and the
# forgejo worker's tea commands are not written into this block yet.
fm_pr_text_valid() {  # <pr> <mode> <forge> <caller>
  local pr=$1 mode=$2 forge=$3 caller=$4
  case "$pr" in
    auto) return 0 ;;
    manual) ;;
    *)
      echo "error: $caller: unknown PR-text posture '$pr' (expected auto or manual)" >&2
      return 1 ;;
  esac
  if [ "$mode" != no-mistakes ]; then
    echo "error: $caller: pr=manual ships mode=no-mistakes only - direct-PR already leaves the PR text to the worker and local-only opens no PR" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: pr=manual ships on a GitHub-style forge with no forge binding only, not forge=$forge" >&2
    return 1
  fi
  return 0
}

# Closed-set gate for the linked issue a task closes. Only a no-mistakes ship
# with no forge binding passes `--closes` to a pipeline whose pull request
# GitHub can link; every other delivery has no run to carry it.
fm_closes_valid() {  # <issue> <mode> <forge> <caller>
  local closes=$1 mode=$2 forge=$3 caller=$4
  [ -n "$closes" ] || return 0
  case "$closes" in
    0* | *[!0-9]*)
      echo "error: $caller: closes '$closes' is not a positive issue number" >&2
      return 1 ;;
  esac
  if [ "$mode" != no-mistakes ]; then
    echo "error: $caller: a linked issue is carried by the no-mistakes pipeline only, not mode=$mode" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a linked issue is supported on a GitHub-style forge with no forge binding only, not forge=$forge" >&2
    return 1
  fi
  return 0
}

# The task branch prefix: <branch> with its trailing <task-id> removed, or
# empty when the branch is the bare task id or does not end with it.
fm_ship_branch_prefix() {  # <branch> <task-id>
  local branch=$1 id=$2
  case "$branch" in
    *"$id") printf '%s\n' "${branch%"$id"}" ;;
    *) printf '\n' ;;
  esac
}

# A task's optional base branch replaces the repository default as the branch
# its copy starts from and its delivery lands on: the pull request's base for
# no-mistakes and direct-PR, the locally fast-forwarded branch for local-only.
# bin/fm-brief.sh records it as a "Base branch: <name>" line under the brief's
# `# Setup` heading, bin/fm-spawn.sh takes it as --base-branch, refuses a brief
# whose Base branch lines (fm_brief_base_branches) disagree, and records
# base_branch= in the task metadata, and every later consumer reads that
# metadata field rather than the clone's origin/HEAD record. It is refused on
# every forge other than none; a Gerrit publish path, for one, targets the
# change's own branch.
fm_base_branch_valid() {  # <base> <mode> <forge> <caller>
  local base=$1 mode=$2 forge=$3 caller=$4
  [ -n "$base" ] || return 0
  if [ "${base#-}" != "$base" ] || ! git check-ref-format --branch "$base" >/dev/null 2>&1; then
    echo "error: $caller: base branch '$base' is not a valid git branch name" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a base branch is not supported on forge=$forge" >&2
    return 1
  fi
  return 0
}

# Print the value of every "Base branch: <name>" line that directly follows the
# base-variant Setup sentence bin/fm-brief.sh writes; return 1 when there is
# none. Any other "Base branch:" line is prose and ignored.
fm_brief_base_branches() {  # <brief>
  awk '
    setup && sub(/^Base branch: /, "") { print; n++ }
    { setup = /^You are in a disposable git worktree of .*, at a detached HEAD on a clean copy of its base branch\.$/ }
    END { exit !n }
  ' "$1"
}

fm_ship_rule_one() {  # <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-}
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  local branch=${3:-fm/$id} target='the default branch' landing='the merge into local `main`'
  fm_forge_valid_for_mode "$forge" "$mode" fm_ship_rule_one || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_ship_rule_one || return 1
  if [ -n "$base" ]; then
    target="the base branch \`$base\` or the default branch"
    landing="the fast-forward of the local base branch \`$base\`"
  fi
  if [ "$forge" = gerrit ]; then
    printf '%s\n' "1. Never push with git and never create a change except through the one \`gerrit-axi publish --squash\` your Definition of done names. Never run \`gerrit-axi submit\`, never vote or review a change by any path, including \`gerrit review\` or a label option on a push, and never abandon one: a human reviewer approves and submits it on the server."
    return 0
  fi
  if [ "$forge" = external ]; then
    local prefix prefixed=''
    prefix=$(fm_ship_branch_prefix "$branch" "$id")
    [ -z "$prefix" ] || prefixed=" or any \`$prefix\`-prefixed branch"
    fm_external_review_backup || return 1
    printf '%s' "1. Never push to \`origin\`, or to any remote whose URL is the project's shared server, and never push your \`$branch\` branch$prefixed to any remote. The review tool named in your Definition of done uploads its own snapshot, so publishing needs no push. Never approve, merge, or move the review past the stopping point your Definition of done names; a human does that."
    if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
      printf ' %s' "The one push you may make is a durable copy to the personal backup remote \`$FM_REVIEW_BACKUP_REMOTE\`: \`git push $FM_REVIEW_BACKUP_REMOTE HEAD:refs/heads/$FM_REVIEW_BACKUP_PREFIX$id\`."
    fi
    printf '\n'
    return 0
  fi
  case "$mode" in
    direct-PR)
      printf '%s\n' "1. Never push to $target (push only your \`$branch\` branch). Never merge a PR."
      ;;
    local-only)
      printf '%s\n' "1. Never push to any remote and never open a PR. Work only on your \`$branch\` branch; firstmate handles $landing."
      ;;
    no-mistakes)
      printf '%s\n' "1. Never push to $target. Never merge a PR."
      ;;
    *)
      echo "error: fm_ship_rule_one: unknown delivery mode '$mode'" >&2
      return 1
      ;;
  esac
}

# Return 0 when a Task subsection still consists only of its scaffold
# placeholder. A missing file and legacy briefs carry no such placeholders.
fm_brief_task_placeholders_present() {  # <file>
  local file=$1 intent spec
  [ -f "$file" ] || return 1
  intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
  spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
  [ "$(printf '%s' "$intent" | tr -d '[:space:]')" = '{TASK}' ] && return 0
  [ "$(printf '%s' "$spec" | tr -d '[:space:]')" = '{FIRSTMATE_SPEC}' ] && return 0
  return 1
}

# Print the words of every provenance-marked line in a legacy `# Task` body.
# The marker is read the way bin/fm-brief-heading-lib.sh reads a heading: a
# line inside a ``` or ~~~ fenced block, or indented four spaces or a tab as an
# indented example, is never a marked line, so a fenced `Captain:` sample cannot
# pass the provenance gate as the ship contract's intent (issue 3608).
fm_brief_marked_captain_words() {  # <task-body>
  printf '%s\n' "$1" | awk '
    {
      scan = $0
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      if (marker_len >= 3) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
        next
      }
      if (fenced || substr(scan, 1, 1) ~ /^[ \t]$/) next
      if (match(scan, /^(\[captain\]|Captain('\''s (words|ask|intent))?:)[[:space:]]*/)) {
        words = substr(scan, RLENGTH + 1)
        if (words ~ /[^[:space:]]/) print words
      }
    }
  '
}

fm_brief_intent_overlay() {  # <captain-intent>
  cat <<'EOF'

# Current no-mistakes intent contract
This section supersedes every earlier brief instruction about constructing `--intent`, but not later clarifications actually supplied by the captain.
Use everything under `## Captain intent authorized for --intent` through the end of this brief, including any nested subheadings but excluding that heading, plus any later words the captain actually supplied as `--intent`; never include Firstmate specification or other mixed Task content.
On a private repository, preserve those words without adding speaker labels or direct address.
On a public repository or when visibility cannot be established, keep this private brief word for word, write the task intent file as a paraphrase that keeps every requirement and boundary without repeating the captain's sentences or identifying details, and run the privacy check command the Definition of done renders until clean before your first push or run, publishing only as the Definition of done requires.
Firstmate-authored constraints, acceptance criteria, implementation details, decisions, and tradeoffs are specification, not captain intent.
The Definition of done's rule that `--intent` must be self-sufficient still governs the string you pass: resolve any report, decision, or PR the intent below refers to into its substance rather than passing the pointer.

## Captain intent authorized for --intent
EOF
  printf '%s\n' "$1"
}

# Accept the current two-subsection contract only when both bodies have content;
# briefs predating that contract remain valid when their # Task body has content.
fm_brief_task_content_valid() {  # <file>
  local file=$1 intent spec task has_intent=0 has_spec=0
  [ -f "$file" ] && [ -r "$file" ] || return 1
  fm_brief_task_heading_present "$file" "## Captain's intent" && has_intent=1
  fm_brief_task_heading_present "$file" "## Firstmate spec" && has_spec=1
  if [ "$has_intent" -eq 1 ] || [ "$has_spec" -eq 1 ]; then
    [ "$has_intent" -eq 1 ] && [ "$has_spec" -eq 1 ] || return 1
    intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
    spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
    [ -n "$(printf '%s' "$intent" | tr -d '[:space:]')" ] || return 1
    [ -n "$(printf '%s' "$spec" | tr -d '[:space:]')" ] || return 1
    return 0
  fi
  task=$(fm_brief_heading_body "$file" "# Task")
  [ -n "$(printf '%s' "$task" | tr -d '[:space:]')" ]
}

# Print the first `## Captain's intent` body line that opens with an operator
# address spelling; fail when there is none. The body is never rewritten.
fm_brief_intent_address_line() {  # <file>
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    /^[[:space:]]*(Captain('\''s (words|ask|intent))?:|Captain,)/ { print; found = 1; exit }
    END { exit !found }
  '
}

# The `nm-<run>-<step>` decision key this block mandates is load-bearing beyond
# the brief itself: the watcher binds an open `needs-decision` to the run a
# crew's current state reports by matching exactly that shape
# (wedge_wait_evidence in bin/fm-watch.sh, through
# status_has_open_needs_decision in bin/fm-classify-lib.sh), which is what buys
# a lane parked at a human-owed gate the long recheck cadence instead of a
# wedge escalation. A gate escalated under any other key still reads as a
# suspected wedge.
fm_ask_user_escalation_block() {  # <data-dir> <task-id>
  local data=$1 id=$2
  cat <<EOF
   For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to \`$data/$id/nm-<run>-findings.txt\`, then report the gate with
   \`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=$data/$id/nm-<run>-findings.txt\`
   naming every ask-user finding id from that gate. The status line only points at the file; it never restates or summarizes a finding's content.
EOF
}

# The privacy check command a brief renders for one task.
fm_public_privacy_cmd() {  # [<task-id>] [<base-q>]
  local cmd
  printf -v cmd '%q' "${FM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/bin/fm-public-privacy-check.sh"
  [ -z "${1:-}" ] || printf -v cmd '%s --task %q' "$cmd" "$1"
  [ -z "${2:-}" ] || cmd="$cmd --base $2"
  printf '%s' "$cmd"
}

# Shared public-target publishing privacy rule for every mode that publishes:
# <surface> is what the mode publishes besides commits, a `pr`, a Gerrit
# `change`, or an external `review`. local-only publishes nothing and never
# calls it.
fm_public_privacy_block() {  # <no-mistakes|direct-PR> <pr|change|review> <forge-cli> [<task-id>] [<base-q>]
  local mode=$1 surface=$2 forge_cli=$3 check_cmd intent_clause='' intent_flag=''
  local visibility texts first again flags
  check_cmd=$(fm_public_privacy_cmd "${4:-}" "${5:-}")
  if [ "$mode" = no-mistakes ]; then
    intent_clause='the task intent file, '
    # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
    intent_flag=' `--intent-file <the task intent file>` before a validation run, and'
  fi
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  case "$surface" in
    pr)
      visibility="check whether the repository you target is public with \`$forge_cli\`"
      texts='commit messages, PR title, and PR body'
      first='your first push or validation run'
      again='opening or editing a PR yourself'
      flags=" (passing${intent_flag} \`--pr-title '<title>' --pr-body-file <path>\` before $again)"
      ;;
    change)
      visibility='establish whether the repository you target is public, treating it as public unless you know it is private'
      texts="commit messages (the oldest one is the change's title and description)"
      first='your first validation run or publish'
      [ "$mode" = no-mistakes ] || first='your first publish'
      again='publishing'
      flags=''
      [ "$mode" != no-mistakes ] || flags=' (passing `--intent-file <the task intent file>` before a validation run)'
      ;;
    review)
      visibility='establish whether the repository you target is public, treating it as public unless you know it is private'
      texts='commit messages, review title, and review description'
      first='your first backup push or upload'
      again='uploading'
      flags=" (passing \`--pr-title '<review title>' --pr-body-file <description file>\` before $again)"
      ;;
  esac
  cat <<EOF
Public-target privacy rule: $visibility; a private repository keeps the existing contract unchanged.
When the target repository is public or its visibility cannot be established:
- Keep this brief's \`## Captain's intent\` word for word because it is private.
- Before $first, write ${intent_clause}$texts as a paraphrase that keeps every requirement and boundary without repeating the captain's sentences, and leave out machine names, local account names, home-directory paths, and any other identifying information.
- Run \`$check_cmd\`$flags before $first, and again before $again.
- On any finding, rewrite the text yourself and re-run until clean; do not rewrite text automatically.
- The check reads every commit, so removing a value in a later commit does not clear it: if unpublished local commits fail the check, rewrite those local commits (message or content) before pushing; never rewrite commits that have already been pushed.
- If a finding is in a commit that has already been pushed, stop and report it to firstmate as \`needs-decision\`, naming the commit, file, line, and kind.
- The only way past a finding is an entry the captain records in \`config/public-privacy-allow\`: when a hit is an ordinary word that equals the local account or machine host name, or a string the task requires word for word in a file, report \`needs-decision\` naming the finding and stop until firstmate answers.
EOF
}

# How a worker brings a run's commits back into its copy when the run skips
# \`push\`, written once for Gerrit and for public targets.
fm_nm_custody_block() {  # <branch>
  local branch=$1
  cat <<EOF
Because \`push\` is skipped, the pipeline's fixes DO NOT arrive in your checkout: each fix round commits onto a branch inside no-mistakes' own local gate repository, and with no push nothing carries those commits back to you.
Your tree never goes dirty and nothing interrupts you, so a passed run whose fixes are still in the gate looks exactly like a passed run whose fixes you already have.
You may not publish until you have closed that gap:
1. After the run reaches its outcome, read \`branch_sync.next_action\` from \`no-mistakes axi status\`.
2. When its code is \`recover_custody\`, run the exact command that status prints - \`no-mistakes axi sync --recover\` - and confirm \`branch_sync.state\` comes back \`custody_returned\` on a clean tree. The printed command is authoritative if it differs. The \`run_pipeline\` next action status reports after recovery is not an instruction to run again: the recovered head is the one the passed run validated, so publish it.
3. Confirm with \`git log\` that \`$branch\` now carries every fix commit the run made, whether or not step 2 was needed.
An unrecovered fix round is an unfinished task, never housekeeping: publishing without it is how the UNFIXED code reaches review.
Your ready report is refused while the run still holds your branch, while its outcome is missing or not passing, or while your HEAD's tree differs from the run's result.
EOF
}

# How a no-mistakes worker publishes to a public target: the run skips every
# step that writes to the forge, so the worker checks the recovered commits
# before it pushes them.
fm_dod_public_publish_block() {  # <branch> <privacy-cmd> <closes>
  local branch=$1 privacy_cmd=$2 closes=$3
  cat <<EOF
## Publishing on a public target
Follow this section when the target repository is public or its visibility cannot be established, and ignore it on a private repository.
There the pipeline must not publish, because nothing checks the text it writes before that text reaches the forge: you push and write the PR yourself.
There, every \`no-mistakes axi run\` for this task takes \`--skip push,pr,ci\`, merged with any \`--skip\` flag triage printed, in place of any narrower \`--skip\` list this brief names, and never takes an issue-closing flag.
EOF
  fm_nm_custody_block "$branch"
  cat <<EOF
Then run \`$privacy_cmd\`, which reads every commit, added line, and added file path.
When only commit messages fail, reword those unpublished commits and change no file, because your ready report needs HEAD to keep the tree the run validated.
When file content or a file path fails, rewrite those unpublished commits and drive a new run before publishing.
Once the check is clean, push only your \`$branch\` branch yourself, with \`--force-with-lease\` only when a later run rebased commits you had already pushed.
EOF
  [ -z "$closes" ] || printf '%s\n' "Put a plain \`Closes #$closes\` line in the PR body you write."
}

# The steps of a worker that writes its own PR, after the run passes.
fm_dod_worker_pr_steps() {  # <forge-cli> <privacy-cmd> <pr-base> <rerun-instruction>
  local forge_cli=$1 privacy_cmd=$2 pr_base=$3 rerun=$4 publish checks
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  if [ "$forge_cli" = tea ]; then
    publish='(`tea pulls list --state open --fields index,head,url`). If one exists, update its title and body with `tea pulls edit <number> --title '\''<title>'\'' --description-file <path>`. Otherwise open it with `tea pulls create --title '\''<title>'\'' --description-file <path>`'
    checks='with `tea pulls list --fields index,ci`, spacing the reads out, until none is pending. A project that reports no checks at all is not a failed check and needs no fix.'
  else
    publish="(\`$forge_cli pr list --head <branch>\`). If one exists, update its title and body with \`$forge_cli pr edit <number> --title '<title>' --body-file <path>\`. Otherwise open it with \`$forge_cli pr create\`"
    checks="with \`$forge_cli pr checks <number> --watch\`, under the ten-minute command limit as the driving block bounds its waits, and run the same command again whenever it returns with checks still pending. \`$forge_cli pr checks\` exits 1 when the project reports no checks at all: that is not a failed check and needs no fix."
  fi
  cat <<EOF
1. Write the PR body to a file of your own under the scratch location rule 2 names, and verify it with \`head\` before using it. Match the title and body style of the project's recent merged PRs and its contribution guide, in plain English for a reviewer who lacks your context, with no direct address, and keep any issue reference the captain's intent names. On a public target or when visibility cannot be established, follow the public-target privacy rule above and run \`$privacy_cmd --no-git --pr-title '<title>' --pr-body-file <path>\` before creating or editing the PR.
2. Find the PR for your branch first $publish from the pushed branch, ready for review, not a draft$pr_base.
3. Never post a comment or review on the PR or on any other thread, and never rely on the pipeline for the PR text: it is yours on every push.
4. Wait for the PR's checks $checks If a check fails, commit the fix, $rerun, and update the PR text if the change affects it.
EOF
}

# The forge-independent middle of the no-mistakes contract: how a worker drives
# the pipeline, what `--intent` may carry, and the two firstmate-specific rules.
# Written once; only the two sentences about a green PR depend on the forge
# (skipped on gerrit and under pr=manual's `no-ci`), and `forge=forgejo` names
# `tea` instead of `gh-axi` as the forge CLI for the target-visibility check.
fm_nm_driving_block() {  # <forge|no-ci>
  local pr_return_line='' pr_reattach_clause=';' drive_block wait_cfg admit_shape forge_cli=gh-axi
  [ "$1" != forgejo ] || forge_cli=tea
  if [ "$1" != gerrit ] && [ "$1" != no-ci ]; then
    pr_return_line="Only a drive call's return reports the green PR: \`no-mistakes axi status\` shows progress but never reports \`checks-passed\` while the ci step is still monitoring the PR for merge, so never wait on a status poll for the next gate or outcome.
"
    pr_reattach_clause="; once checks are green it returns \`checks-passed\` immediately, and"
  fi
  # config/wait-no-turns selects the foreground drive. Absent, the text matches
  # the backgrounded drive a home had before that flag.
  wait_cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  if [ -e "$wait_cfg/wait-no-turns" ]; then
    admit_shape="as ONE foreground call and let it block, the same way you run the drive call"
    drive_block="Drive the run with ONE foreground \`no-mistakes axi run\` and let it block.
It bounds its own hold for you: \`--wait\` (default 8m) exists precisely so a harness with a ten-minute command cap gets a structured return instead of being killed mid-hold.
Declare that wait using the brief's status-reporting rule before the foreground drive call.
Never background a wait, and never arm a timer to stand in for one: a backgrounded call returns in milliseconds, so it does not wait at all, and every timer left behind fires later as a paid wake for nothing.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - that is not a failure: reattach at once by re-running \`no-mistakes axi run\` without flags, and issue the same foreground call again, one at a time, until a gate or outcome comes back${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  else
    admit_shape="backgrounded the same way as the drive call, acting only on its return when it finishes"
    drive_block="One drive call blocks until the next gate or outcome, which routinely outlives what your harness lets a single command run: Claude Code kills a command at ten minutes maximum, while one fix round is capped around thirty minutes.
So background the drive call with \`--wait 55m\`, which covers a whole fix round, instead of sitting in one blocking hold your harness will kill, and act only on its return when it finishes.
Never loop \`sleep\` and \`no-mistakes axi status\` while it runs.
Declare that wait using the brief's status-reporting rule before waiting on the backgrounded drive call.
Where a harness's own command limit is not established, assume it bounds commands and use that same backgrounded shape.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - reattach at once by re-running \`no-mistakes axi run --wait 55m\` with no other flags, backgrounded the same way${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  fi
  local admit_q
  printf -v admit_q '%q' "${FM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/bin/fm-validation-admit.sh"
  cat <<EOF
You drive no-mistakes by responding to its gates, not by implementing fixes.
Before the \`no-mistakes axi run\` that starts a NEW run - never before reattaching to a run that already exists - do these, in order:
1. Run \`$admit_q --wait 480\` ${admit_shape}, and go on when it returns, whatever its verdict: it waits, at most eight minutes, while the machine is too loaded for another validation run, so runs that finish together do not all start at once; it never forbids a start.
2. Then, immediately before \`no-mistakes axi run\` and where the installed no-mistakes has \`no-mistakes axi triage\`, run \`no-mistakes axi triage --conflicts\`, so it judges the base and the branches in validation as they are after the wait.
   When it reports a conflict with the base branch, main has moved under you: merge or rebase the current base into your branch, regenerate any generated file the conflict touched with the project's own generator, rerun the project's tests, commit, and check again, so the run does not meet a conflict main already made.
   When it reports a conflict with a branch in validation, do not start: append \`needs-decision [at=<epoch>] [key=nm-triage-stop]: {the conflicting branch and the files}\` and stop.
   A conflict with another open pull request is advice, not a stop: name the pull request and files in your status line and go on.
   When it exits 2 because it cannot check, go on and let \`no-mistakes axi run\` judge.
3. When \`no-mistakes axi run\` (or \`axi triage\`) stops before starting with a triage verdict, do not start it another way: append \`needs-decision [at=<epoch>] [key=nm-triage-stop]: triage stop {rules it named}; {the facts it printed}\` and stop.
   Never pass \`--triage-override\` on your own judgement; pass it only when firstmate's reply for this run tells you to, with the reason that reply gives.

Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, base \`--intent\` only on this brief's \`## Captain's intent\` subsection body, not its heading, plus any later words the captain actually said.
On a private repository, preserve the actual words without adding speaker labels or direct address; the subsection heading supplies provenance outside the pipeline input.
For a legacy brief with no such subsection, include only words on lines marked \`[captain] \`, excluding that metadata prefix; never copy its mixed \`# Task\` wholesale.
If it has no provenance-marked captain words, stop and ask firstmate instead of starting no-mistakes.
Do not include \`## Firstmate spec\`, later Firstmate build constraints, or your own decisions and tradeoffs.
Keep the intent private to your task: write it to a file inside your own task data directory and pass it with \`--intent-file\`, never at a fixed shared path such as \`/tmp/intent.txt\`, because concurrent workers would overwrite each other's intent and a gate run would review the wrong one.
A later run on this branch passes that same file, byte for byte, unless firstmate relays new captain words or a gate accepted a corrected intent, because a changed intent forces a full review again.
The \`--intent\` string you pass must be self-sufficient: that string plus the codebase must let a reader reconstruct roughly the same specification, without depending on a separate report, a PR, or context that lives only in this conversation.
When the captain's intent refers to a report, decision, or PR ("do items 1, 2, 3, and 7 of the report"), write the substance of the referenced items into \`--intent\` in the captain's terms (or paraphrased when the target is public or its visibility cannot be established), not only the pointer; that substance is the captain's ask by reference, while Firstmate's build instructions and your own decisions still stay out.
This replaces the no-mistakes skill's advice to enrich \`--intent\` with decisions and tradeoffs; that advice does not apply to Firstmate-dispatched work.
Before starting, compare that intent with \`git diff --stat main...HEAD\` and remove whole any item the change deliberately leaves out, without rewording the rest.
An intent-conformance finding in the first review round is settled before any fix round and never approved around: narrow the intent with that gate's correct-intent response, whose corrected file becomes the one later runs pass, or fix the scope, escalating first when it is an ask-user finding.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.
Each run gets one review, at most one fix round, and one re-review:
- At the first review gate, after any ask-user finding has gone through the escalation rule below, request the fix round with every error and warning selected except a finding firstmate or the captain decided not to fix, which goes in \`--ignore\`, since every finding must appear in \`--findings\` or \`--ignore\`; approve when only info findings exist. The changes-only run in the last item below is the one exception.
- At the re-review after that fix round, approve whatever is left: never answer fix again to restart the loop, and do not escalate a leftover ask-user finding; every finding still open goes into the PR body's review section, which you write in yourself wherever you write the PR body.
- If an approved leftover has severity \`error\`, the task is not done: once the run has finished and returned the branch, fix those errors by hand on your branch, commit, and run the gate once more, whose review then covers only the new changes; if that run's first review gate reports an error, append \`needs-decision [at=<epoch>]: {the open errors}\` and stop at that gate instead of requesting a fix round or fixing again.
Never abort a run once its review step has started: answer every finding at the gate - fix, correct-intent, or approve - never by aborting, hand-fixing, and re-running.
The one exception is a firstmate steer relaying a captain instruction that invalidates the work being validated.

$drive_block
A killed or timed-out call is never evidence the daemon died: the daemon accepts your response immediately and runs the round in the background, so the call was only ever waiting for a read while the run kept working.
Reattach and keep going rather than reporting the pipeline blocked; rule 7 owns the checks that decide when a pipeline block is real.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  The one exception is a leftover at the re-review, which you approve under the review-loop rule above.
  Firstmate applies \`ask-user-authority\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.
EOF
}

# How a worker on a forge=gerrit project publishes, shared by both publishing
# modes so the one push, the Change-Id rule, and the ready report are written
# once. gerrit-axi owns the squash mechanics; this names the one call and what
# to read back from it.
fm_gerrit_publish_block() {
  cat <<EOF
Publish from this copy with \`gerrit-axi\`, never with \`git push\`:
1. Run \`git fetch origin\` so the server's branch tip is in this repository; \`gerrit-axi\` reads its base off the server and refuses when that tip is not here.
2. Run \`gerrit-axi publish --squash --json\`, adding \`--branch <b>\` only when the task names a target branch other than the server's default.
   It is one push to \`refs/for/<branch>\` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any \`Change-Id\` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a \`Change-Id\`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass \`--stack\`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: \`ok\` must be \`true\`, and the one row of its \`changes\` table is your change. Its \`url\` is the change URL; when \`url\` is null, write \`https://<host>/c/<project>/+/<change>\` from your \`origin\` remote's host and that row's \`project\` and \`change\`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append \`done [at=<epoch>]: PR {change url} published for review\` to the status file and stop. You are finished.
That \`done:\` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A \`done:\` whose URL is not the canonical \`https://<host>/c/<project>/+/<number>\` change URL is refused.
There is no pull request, no \`gh-axi\` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
EOF
}

# Shared pre-handoff triage verdict rule for PR-based no-mistakes ships
# (standard PR and pr=manual). Gerrit, direct-PR, local-only, and external
# blocks never call this helper and render unchanged.
fm_nm_triage_verdict_block() {  # <branch> <forge-cli> <pr> <base> <base-q> <closes> <pr-base> [<task-id>]
  local branch=$1 forge_cli=$2 pr=$3 base=$4 base_q=$5 closes=$6 pr_base=$7 task_id=${8:-}
  local triage_cmd='no-mistakes axi triage' required_flags='' add_clause='adding only the flags this contract requires below'
  local require_nm_rule skip_closes='' gate_skip_q gate_skip_cmd gate_skip_record privacy_cmd
  local skip_merge_base='merge the current base branch first if your branch conflicts with it'
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  local skip_pr_target=", against the task's base branch when it has one" checks_clause
  printf -v gate_skip_q '%q' "${FM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/bin/fm-gate-skip.sh"
  privacy_cmd=$(fm_public_privacy_cmd "$task_id" "${base:+$base_q}")
  gate_skip_cmd="$gate_skip_q check"
  gate_skip_record="$gate_skip_q record-pr"
  if [ -n "$task_id" ]; then
    local task_q
    printf -v task_q '%q' "$task_id"
    gate_skip_cmd="$gate_skip_cmd --task $task_q"
    gate_skip_record="$gate_skip_record --task $task_q"
  fi
  if [ -n "$base" ]; then
    triage_cmd="no-mistakes axi triage --base-branch $base_q"
    gate_skip_cmd="$gate_skip_cmd --base-branch $base_q"
    required_flags="\`--base-branch $base_q\`"
    skip_merge_base="merge the current base branch \`$base\` first if your branch conflicts with it"
    skip_pr_target=$pr_base
  fi
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  require_nm_rule='triage'\''s answer does not apply except `verdict: stop`: follow the existing handoff and pipeline flow below and always run a full pipeline with no skipped gate and no `--skip` flag, because that check accepts a PR only when `review`, `test`, and `document` all completed, and triage does not detect it. On a public target or when visibility cannot be established, that run would publish unchecked text: do not append `done:`, do not start a run, and do not skip the gate; stop and report `needs-decision [at=<epoch>] [key=nm-public-attestation]: the required require-no-mistakes check needs the pipeline to publish, which a public target does not allow`.'
  if [ -n "$closes" ] && [ "$pr" != manual ]; then
    required_flags="${required_flags:+$required_flags, }\`--closes $closes\`"
    skip_closes=", with a plain \`Closes #$closes\` line in its body"
  fi
  if [ "$pr" = manual ]; then
    required_flags="${required_flags:+$required_flags, }\`--skip pr,ci\` (merging its steps into any \`--skip\` flag triage printed)"
    # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
    require_nm_rule='do not append `done:`, do not start a run, and do not skip the gate; stop and report `needs-decision [at=<epoch>] [key=nm-pr-manual-attestation]: the hand-written PR setting (pr=manual) conflicts with the required require-no-mistakes check, because the pipeline does not write the PR body`.'
  fi
  if [ -n "$required_flags" ]; then
    add_clause="$add_clause, including $required_flags"
  fi
  if [ "$forge_cli" = gh-axi ]; then
    checks_clause="wait for the PR's checks with \`gh-axi pr checks <number> --watch\` (a project that reports no checks is not a failure; \`gh-axi pr checks\` exits 1 in that case)"
  else
    checks_clause="wait for the PR's checks with \`$forge_cli\` (a project that reports no checks is not a failure)"
  fi
  cat <<EOF
Once the work is committed on \`$branch\` and before appending the first \`done:\` handoff, run \`$triage_cmd\` and obey its \`verdict:\` line - never decide from a line count, a tier, or any other field:
- Where any workflow under \`.github/workflows\` uses the \`require-no-mistakes\` action, ${require_nm_rule}
- Before acting on \`verdict: go\` or \`verdict: stop\`, run \`$gate_skip_cmd\` and obey its output - never judge a line count yourself: when it prints \`gate-skip: skip\` and exits 0, follow the \`verdict: skip\` path below (the script already ran the configured test and lint commands on this head and logged the skip), record the opened PR with \`$gate_skip_record --head "\$(git rev-parse HEAD)" --pr-url <url>\`, and re-run \`$gate_skip_cmd\` after any check-fix commit; otherwise follow the triage verdict below unchanged.
- \`verdict: go\`: run the project's local tests for the change and have them passing before the run (the command triage prints may skip the pipeline's \`test\`, \`lint\`, and \`document\` steps), then follow the handoff and pipeline flow below (the pre-start headroom wait, conflict check, and stop handling stay in force), except run \`$triage_cmd\` again immediately before starting the run and execute the exact command that last call printed with its flags unchanged, replacing its \`--intent "..."\` placeholder with \`--intent-file <the task intent file>\`, and $add_clause (if that last call's verdict changed, obey its new verdict).
- \`verdict: stop\`: do not append \`done:\` and do not start a run; stop and escalate using the \`nm-triage-stop\` escalation in step 3 below, and never pass \`--triage-override\` on your own judgement.
- If no triage command is installed, triage errors, or it prints no recognised \`verdict:\` line: follow the existing handoff and pipeline flow below unchanged.
- Any other \`verdict: skip\`: skip the gate run and the first \`done:\` handoff; run the project's local tests for the change, $skip_merge_base, push only your \`$branch\` branch, and open a ready-for-review PR (not a draft) with \`$forge_cli\`${skip_pr_target}${skip_closes} (update the existing PR if one is already open for \`$branch\`); on a public target or when visibility cannot be established, follow the public-target privacy rule below and run \`$privacy_cmd\` before your first push and again before opening or updating the PR; then ${checks_clause}, fix any failure with a new commit, and run \`$triage_cmd\` again, obeying its new verdict.
- After a skipped-gate PR's checks are green (or when the project reports no checks), confirm the PR is not a draft using the read-back check below, and confirm that \`git rev-parse HEAD\` equals the PR's head commit on the forge (if they differ, push first and wait for the checks again); then append \`done [at=<epoch>]: PR {url} checks green\` and stop.
EOF
}

# The no-mistakes block for a pr=manual project, where the worker owns the PR
# title and body. The pipeline's pr step would rewrite them on every validated
# push, so the run skips `pr` and, with no PR for it to watch, `ci`; push stays,
# so the validated head reaches the forge and the ready report's named-head
# check holds unchanged. The worker then opens or updates the PR and watches its
# checks itself. Shaped like the gerrit block: skip flags, the shared driving
# block, then what to do once the run passes. Callers are fm_dod_block only.
fm_dod_manual_pr_block() {  # <branch> <forge-cli> <draft-check> <contract-suffix> <nm-base> <pr-base> <base> <base-q> <closes> [<task-id>]
  local branch=$1 forge_cli=$2 draft_check=$3 suffix=$4 nm_base=$5 pr_base=$6 base=$7 base_q=$8 closes=$9 task_id=${10:-}
  local privacy_cmd
  privacy_cmd=$(fm_public_privacy_cmd "$task_id" "$base_q")
  cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes$suffix pr=manual
Ship branch: $branch
This project's pull-request text is written by hand: the pipeline's \`pr\` step would rewrite the title and body you write on every validated push, so **no-mistakes runs here as a validation pass that pushes the branch**, and you then open the PR yourself. On a public target you push as well, as "Publishing on a public target" below says.
Pass \`--skip pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else beyond what \`no-mistakes axi triage\` prints: \`review\`, \`test\`, \`document\`, \`lint\`, and \`push\` still run unless triage skips them, and \`ci\` has no pipeline-opened PR to watch.
The task is complete only when committed on your branch.
EOF
  fm_nm_triage_verdict_block "$branch" "$forge_cli" manual "$base" "$base_q" "$closes" "$pr_base" "$task_id"
  cat <<EOF
When you believe it is complete and triage does not skip the gate, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate and push.
That first \`done:\` is the handoff that starts the pipeline, which owns the push; it is not a request to push from this copy, except on the triage \`verdict: skip\` path above or on a public target, where you push \`$branch\` yourself.
${nm_base}
EOF
  fm_public_privacy_block no-mistakes pr "$forge_cli" "$task_id" "$base_q"
  printf '\n'
  fm_nm_driving_block no-ci
  printf '\n'
  fm_dod_public_publish_block "$branch" "$privacy_cmd" "$closes"
  cat <<EOF

## Opening the pull request
When the run's outcome is passed, passed-with-skips, or passed-with-override, and on a public target the branch is pushed as above, write the PR title and body yourself and publish them with \`$forge_cli\`:
EOF
  fm_dod_worker_pr_steps "$forge_cli" "$privacy_cmd" "$pr_base" "drive a new run with the same \`--skip\` flags (on a public target, then recover, check, and push again)"
  cat <<EOF
Then read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That CI-ready \`done:\` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the last run; the check tests that commit, not merely that a branch moved.
On a public target the run pushes nothing: there it is accepted only when that HEAD is pushed and carries the tree the run validated, so only commit messages may change after the last run.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
EOF
}

fm_dod_block() {  # <mode> <task-id> [branch] [<forge>] [<base>] [<consent>] [<pr>] [<closes>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-} consent=${6:-} pr=${7:-auto} closes=${8:-}
  local branch=${3:-fm/$id} pr_base='' nm_base='' nm_closes='' nm_closes_manual='' contract_closes='' base_q='' contract_forge='' contract_consent='' forge_cli=gh-axi draft_check adapter privacy_cmd
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  local lo_track='Keep your branch a clean fast-forward onto the current default branch - if `main` has advanced, rebase onto it so the eventual merge stays a fast-forward.'
  # shellcheck disable=SC2016
  local lo_land='The configured merge authority approves the ready branch, then firstmate merges it into local `main` through the guarded fast-forward path.'
  fm_forge_valid_for_mode "$forge" "$mode" fm_dod_block || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_dod_block || return 1
  fm_pr_text_valid "$pr" "$mode" "$forge" fm_dod_block || return 1
  fm_closes_valid "$closes" "$mode" "$forge" fm_dod_block || return 1
  if [ -n "$closes" ]; then
    contract_closes=" closes=$closes"
    nm_closes="This task closes issue #$closes: pass \`--closes $closes\` on every \`no-mistakes axi run\` that starts a run, including a new run after a failed or cancelled one, because a run started without it drops the closing reference from the PR body.
"
    nm_closes_manual="This task closes issue #$closes: put a plain \`Closes #$closes\` line in the PR body you write, because the skipped \`pr\` step writes no closing reference.
"
  fi
  if [ -n "$consent" ]; then
    if [ "$mode" = local-only ]; then
      echo "error: fm_dod_block: upstream consent authorizes a publication that local-only never performs; drop it" >&2
      return 1
    fi
    contract_consent=" upstream-consent=$consent"
  fi
  draft_check="(\`gh-axi pr view <number>\` must print \`draft: no\`, where <number> is the PR number from your PR URL); if it is a draft, mark it ready with \`gh-axi pr ready <number>\`."
  if [ "$forge" = forgejo ]; then
    contract_forge=' forge=forgejo'
    forge_cli=tea
    draft_check="(\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` must show \`draft\` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as \`WIP:\`, so if it is a draft, remove that prefix with \`tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'\`."
  fi
  if [ -n "$base" ]; then
    printf -v base_q '%q' "$base"
    lo_track="This task's base branch is \`$base\`, not the repository default: keep your branch a clean fast-forward onto it - if \`$base\` has advanced, rebase onto it so the eventual landing stays a fast-forward - and never rebase onto the default branch."
    lo_land="The configured merge authority approves the ready branch, then firstmate fast-forwards the local base branch \`$base\` to it through the guarded landing path; the clone's default-branch record plays no part."
    pr_base=", against the base branch \`$base\` (\`--base $base_q\`), not the repository default"
    nm_base="This task's base branch is \`$base\`, not the repository default: pass \`--base-branch $base_q\` on every \`no-mistakes axi run\` that starts a run, so the pipeline rebases onto, opens its PR against, and watches CI for that branch.
"
  fi
  case "$mode:$forge" in
    direct-PR:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This task ships **direct-PR** to a Gerrit review server: you publish the change yourself, without the no-mistakes pipeline.
Gerrit has no pull requests, so there is nothing to open; publishing creates the change.
The task is complete only when committed on your branch.
When it is implemented and committed, publish it.
EOF
      fm_public_privacy_block direct-PR change '' "$id"
      fm_gerrit_publish_block
      cat <<EOF
Do NOT run /no-mistakes.
EOF
      ;;
    no-mistakes:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This project's review server is Gerrit: it has no pull requests and no forge CI the pipeline can watch, so **no-mistakes runs here as a review pass that ends at a ready branch**, and you then publish that branch as one change.
Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else: \`review\`, \`test\`, \`document\`, and \`lint\` are the whole point of the run.
Those three are the only steps that reach a forge, and skipping them is a supported outcome, not a degraded one.
The task is complete only when committed on your branch.
Run no standing \`/code-review\` or \`/simplify\` before the pipeline, whose review covers the change; where an \`nm-triage\` command is installed, follow its pre-gate line instead.
When you believe it is complete, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate.
That first \`done:\` is the handoff that starts the pipeline; it is not a request to publish.

EOF
      fm_nm_driving_block "$forge"
      cat <<EOF

EOF
      fm_nm_custody_block "$branch"
      printf '\n'
      fm_public_privacy_block no-mistakes change '' "$id"
      cat <<EOF

When the run's outcome is passed, passed-with-skips, or passed-with-override and step 3 holds, publish.
The squashed change carries only the oldest commit's message, so the pipeline's own fix commits never reach the reviewer's description; your report is how they reach the captain.
After publishing and immediately before your ready report, append one line \`note [at=<epoch>]: pipeline changes: {finding} - {fix it made}; {finding} - {fix it made}\` to the status file, one short clause per finding the run fixed, taken from the run's \`fixes\` table and the gate findings its drive calls returned (\`no-mistakes axi logs --step <step> --full\` has the detail); write \`note [at=<epoch>]: pipeline changes: none\` when it fixed nothing.
EOF
      fm_gerrit_publish_block
      ;;
    direct-PR:external)
      fm_external_review_backup || return 1
      adapter=$(fm_external_review_adapter_body) || return 1
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=external$contract_consent
Ship branch: $branch
This task ships **direct-PR** through an external review tool: the tool uploads a snapshot of your local commits itself, so you never push a branch to publish, and there is no pull request to open.
The task is complete only when committed on your branch.
EOF
      fm_public_privacy_block direct-PR review '' "$id"
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Before uploading, push a durable copy to the backup remote as your first rule names; your done is accepted only when that copy holds your HEAD."
      fi
      cat <<EOF
Follow the review tool instructions below to validate, upload, and bring the review to the stopping point they name.
Write the review title and description in plain English for a reviewer who lacks your context, with no direct address.
Then append \`done [at=<epoch>]: review {url} uploaded for review\` to the status file and stop, with the review's full URL exactly as the tool printed it.
EOF
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Commit nothing after uploading; if you must change the work, commit it, refresh the backup copy, and upload again before reporting done."
      else
        printf '%s\n' "Commit nothing after uploading; if you must change the work, commit it and upload again before reporting done."
      fi
      cat <<EOF
Do NOT run /no-mistakes. A human approves and merges the review; firstmate relays the outcome.

## Review tool instructions (home configuration)
EOF
      printf '%s\n' "$adapter"
      ;;
    direct-PR:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR$contract_forge$contract_consent
Ship branch: $branch
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
When it is implemented and committed, push your branch and open a PR with \`$forge_cli\` that is ready for review, not a draft$pr_base.
EOF
      fm_public_privacy_block direct-PR pr "$forge_cli" "$id" "$base_q"
      cat <<EOF
Before you report done, read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url}\` to the status file and stop.
That \`done:\` is accepted only when this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      ;;
    local-only:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only
Ship branch: $branch
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`$branch\`. Do NOT push, do NOT open a PR, do NOT merge.
A \`done:\` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
$lo_track
When it is implemented and committed, append \`done [at=<epoch>]: ready in branch $branch\` to the status file and stop.
$lo_land
EOF
      ;;
    no-mistakes:*)
      if [ "$pr" = manual ]; then
        [ -z "$nm_base" ] || nm_base="This task's base branch is \`$base\`, not the repository default: pass \`--base-branch $base_q\` on every \`no-mistakes axi run\` that starts a run, so the pipeline rebases onto that branch, and open the PR against it with \`--base $base_q\`.
"
        fm_dod_manual_pr_block "$branch" "$forge_cli" "$draft_check" "$contract_forge$contract_consent$contract_closes" "$nm_base$nm_closes_manual" "$pr_base" "$base" "$base_q" "$closes" "$id"
        return
      fi
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes$contract_forge$contract_consent$contract_closes
Ship branch: $branch
The task is complete only when committed on your branch.
Run no standing \`/code-review\` or \`/simplify\` before the pipeline, whose review covers the change; where an \`nm-triage\` command is installed, follow its pre-gate line instead.
EOF
      fm_nm_triage_verdict_block "$branch" "$forge_cli" auto "$base" "$base_q" "$closes" "$pr_base" "$id"
      cat <<EOF
When you believe it is complete and triage does not skip the gate, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate and ship a PR.
That first \`done:\` is the handoff that starts the pipeline, which owns the push; it is not a request to push from this copy, except on the triage \`verdict: skip\` path above or on a public target, where you push \`$branch\` and open the PR yourself.
${nm_base}${nm_closes}
EOF
      fm_public_privacy_block no-mistakes pr "$forge_cli" "$id" "$base_q"
      printf '\n'
      fm_nm_driving_block "$forge"
      printf '\n'
      privacy_cmd=$(fm_public_privacy_cmd "$id" "$base_q")
      fm_dod_public_publish_block "$branch" "$privacy_cmd" "$closes"
      cat <<EOF
When the run's outcome is passed, passed-with-skips, or passed-with-override and the branch is pushed, write the PR title and body yourself and publish them with \`$forge_cli\`:
EOF
      fm_dod_worker_pr_steps "$forge_cli" "$privacy_cmd" "$pr_base" "drive a new run with the same \`--skip\` flags, then recover, check, and push again"
      cat <<EOF
Then read the PR back from the forge and confirm it is not a draft $draft_check
Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That \`done:\` is accepted only when this copy's HEAD is pushed and carries the tree the run validated, so only commit messages may change after the last run.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.

## Finishing on a private repository
After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That CI-ready \`done:\` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the run; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
EOF
      ;;
    *)
      echo "error: fm_dod_block: unknown delivery mode '$mode'" >&2
      return 1 ;;
  esac
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>, ignoring
# refs that match the optional <excluded-ref-glob>.
# --contains tests that exact commit, so a branch that moved to a different
# tip does not count.
fm_dod_ref_contains() {  # <repo> <ref-namespace> <sha> [<excluded-ref-glob>]
  local repo=$1 ns=$2 sha=$3 exclude=${4:-} refs ref
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$sha" ] || return 1
  refs=$(git -C "$repo" for-each-ref --format='%(refname)' --contains="$sha" "$ns" 2>/dev/null) || return 1
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    # shellcheck disable=SC2254 # the exclusion is a glob by contract
    [ -n "$exclude" ] && case "$ref" in $exclude) continue ;; esac
    return 0
  done <<EOF
$refs
EOF
  return 1
}

# 0 when a done: note reports the no-mistakes CI-ready PR (`PR <url> checks
# green`, with any surrounding text). bin/fm-crew-state.sh takes its CI-ready
# path on this same test, so every CI-ready line it acts on is gated.
fm_dod_note_reports_ci_ready() {  # <note>
  case "$1" in
    *"checks green"*) ;;
    *) return 1 ;;
  esac
  fm_dod_note_has_pr_reference "$1"
}

# 0 when a note contains a PR/MR URL or a PR #<n> / PR#<n> token,
# not the bare letters PR inside words such as PROD or PROPERTIES.
fm_dod_note_has_pr_reference() {  # <note>
  printf '%s' "$1" \
    | grep -Eq '(^|[^[:alnum:]])PR[[:space:]]*#[0-9]+([^[:alnum:]]|$)|/pull/[0-9]+([^[:alnum:]]|$)|/pulls/[0-9]+([^[:alnum:]]|$)|/merge_requests/[0-9]+([^[:alnum:]]|$)'
}

# 0 when a done: note reports a change published to a Gerrit review server
# (`PR <change url> published for review`), which is the ready report of both
# publishing modes on that forge.
fm_dod_note_reports_published_change() {  # <note>
  case "$1" in
    *PR*"published for review"*) return 0 ;;
  esac
  return 1
}

# 0 when a done: note reports a review uploaded through an external review tool
# (`review <url> uploaded for review`), the ready report on forge=external.
fm_dod_note_reports_uploaded_review() {  # <note>
  case "$1" in
    review\ https://*\ uploaded\ for\ review*) return 0 ;;
  esac
  return 1
}

# The review URL from a `done: review <url> uploaded for review` note, or empty.
fm_dod_review_url_from_done_note() {  # <note>
  local url
  fm_dod_note_reports_uploaded_review "$1" || return 1
  url=${1#review }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The forge=external half of the gate. The snapshot lives in a tool firstmate
# cannot read, so a URL that passes fm_external_review_url_parse is the whole
# claim unless spawn recorded a personal backup remote (backup_remote= and
# backup_prefix= in <meta>); then HEAD must also be on that remote's backup
# namespace. A PR report is refused, because no pull request exists here.
fm_dod_accept_external_review_done() {  # <worktree> <project> <line> <meta>
  local wt=$1 project=$2 line=$3 meta=$4 note url remote prefix sha
  note=$(status_line_note "$line")
  if ! url=$(fm_dod_review_url_from_done_note "$note"); then
    printf '%s\n' "this project ships through an external review tool, so the ready report is \`review <url> uploaded for review\`, never a PR"
    return 1
  fi
  if ! fm_external_review_url_parse "$url"; then
    printf '%s\n' "the review URL $url is not a canonical https review URL (no query, fragment, or forge pull request), or does not match config/external-review-url"
    return 1
  fi
  remote=$(fm_dod_meta_value "$meta" backup_remote)
  [ -n "$remote" ] || return 0
  prefix=$(fm_dod_meta_value "$meta" backup_prefix)
  if [ -z "$prefix" ]; then
    printf '%s\n' "the task records backup remote $remote with no backup prefix, so the durable copy cannot be verified"
    return 1
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ] || ! sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null); then
    printf '%s\n' "named head cannot be verified: worktree missing or not a git copy"
    return 1
  fi
  fm_dod_ref_contains "$wt" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  fm_dod_ref_contains "$project" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  printf '%s\n' "named head $sha is not on the backup remote $remote under $prefix; push the durable copy and fetch it before reporting done"
  return 1
}

# 0 when this ship done: is one the named-head gate must accept or refuse.
# no-mistakes pre-validation done: is the pipeline handoff and is not gated.
# Empty mode is treated as no-mistakes, the unregistered-project default.
fm_dod_should_gate_ship_done() {  # <kind> <mode> <line>
  local note
  [ "$1" = ship ] || return 1
  [ "$(status_line_verb "$3")" = "done" ] || return 1
  note=$(status_line_note "$3")
  case "$2" in
    direct-PR|local-only) return 0 ;;
    no-mistakes|'')
      fm_dod_note_reports_ci_ready "$note" || fm_dod_note_reports_published_change "$note" ;;
    *) return 1 ;;
  esac
}

# The PR/MR URL from a `done: PR <url>...` note, or empty.
fm_dod_pr_url_from_done_note() {  # <note>
  local note=$1 url
  case "$note" in
    PR\ https://*|PR\ http://*) ;;
    *) return 1 ;;
  esac
  url=${note#PR }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The URL of a note that is exactly a ready report (`PR <url>`, `PR <url> checks
# green`, or Gerrit's `PR <url> published for review`), or empty. Anything else
# around the URL is prose, so the caller claims no delivered PR from it.
fm_dod_ready_note_url() {  # <note>
  local url=$1
  case "$url" in 'PR '*) url=${url#PR } ;; *) return 1 ;; esac
  case "$url" in
    *' checks green') url=${url% checks green} ;;
    *' published for review') url=${url% published for review} ;;
  esac
  case "$url" in ''|*[[:space:]]*) return 1 ;; esac
  printf '%s\n' "$url"
}

# 0 when the status log names <url>. A task's newest ready line replaces its
# recorded PR only on this proof that the line is newer than that PR; a recorded
# PR the log never named is the supervisor's own choice.
fm_dod_status_names_pr() {  # <status-file> <url>
  [ -f "$1" ] && [ -r "$1" ] || return 1
  tr -s '[:space:]' '\n' < "$1" | grep -Fx -- "$2" > /dev/null
}

# The last recorded <key>= value in <meta>, or empty.
fm_dod_meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# Read the single owned local landing identity. Never accept rev expressions,
# abbreviated hashes, duplicate fields, or a record with no head.
fm_dod_local_done_head() {  # <meta>
  local value count
  count=$(awk -F= '$1 == "local_done_head" { n++ } END { print n+0 }' "$1") || return 1
  [ "$count" = 1 ] || return 1
  value=$(fm_dod_meta_value "$1" local_done_head) || return 1
  case "$value" in ''|*[!0-9a-f]*) return 1 ;; esac
  case ${#value} in 40|64) printf '%s\n' "$value" ;; *) return 1 ;; esac
}

# Latch the head before reporting readiness, not at landing time. Snapshot
# callers may supply captured meta; compare it with the live record under the
# existing control/meta locks before publishing to the live owner only. A caller
# already holding the live control lock passes control-locked and only the live
# meta lock is taken; one already holding the live meta lock passes meta-locked
# and retains its locks. A snapshot may request a private copy of newly pinned
# metadata so it can compose its observation without reopening the live record.
fm_dod_pin_local_done_head() (  # <state> <id> <meta> <sha> <captured-meta> [control-locked|meta-locked] [<pinned-meta-copy>]
  local state=$1 id=$2 meta=$3 sha=$4 captured=$5 script_dir live control='' lock='' tmp='' pinned
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  # These lazy imports are canonical lint roots. Keep their subshell-local
  # initializers out of ShellCheck's analysis of the sourcing caller's globals.
  # shellcheck source=/dev/null
  . "$script_dir/fm-wake-lib.sh"
  # shellcheck source=/dev/null
  . "$script_dir/fm-backlog-transition-lib.sh"
  live="$state/$id.meta"
  case "${6:-}" in
    meta-locked) ;;
    control-locked)
      lock=$(fm_meta_lock_path "$live") || return 1
      fm_lock_try_acquire "$lock" || return 1
      ;;
    *)
      control="$state/.control-$id.lock"
      lock=$(fm_meta_lock_path "$live") || return 1
      fm_lock_try_acquire "$control" || return 1
      trap 'fm_lock_release "$control" || true' EXIT
      fm_lock_try_acquire "$lock" || return 1
      ;;
  esac
  trap '[ -z "$tmp" ] || rm -f -- "$tmp"; [ -z "$lock" ] || fm_lock_release "$lock" || true; [ -z "$control" ] || fm_lock_release "$control" || true' EXIT
  fm_backlog_record_present "$live" 'local readiness metadata' "$state" || return 1
  cmp -s "$meta" "$live" || return 1
  [ "$(cat "$live")" = "$captured" ] || return 1
  if grep -q '^local_done_head=' "$live"; then
    pinned=$(fm_dod_local_done_head "$live") || return 1
    [ "$pinned" = "$sha" ]
    return
  fi
  tmp=$(mktemp "$state/.local-done-$id.XXXXXX") || return 1
  { cat "$live" && printf '\nlocal_done_head=%s\n' "$sha"; } > "$tmp" || return 1
  [ -z "${7:-}" ] || cp -- "$tmp" "$7" || return 1
  fm_backlog_record_publish "$tmp" "$live" 'local readiness metadata' "$state"
)

# 0 when the copy's current no-mistakes run skipped `push`, so the worker
# published the branch itself. 2 when its status cannot be read. 1 otherwise,
# including when there is no run.
fm_dod_nm_push_skipped() {  # <worktree>
  local out
  [ -n "$1" ] && [ -d "$1" ] || return 1
  out=$(fm_nm_run_checked "$1" "${FM_DOD_QUERY_TIMEOUT:-15}" axi status) || return 2
  paste -d: <(fm_nm_table_column "$out" steps step) <(fm_nm_table_column "$out" steps status) \
    | grep -qx 'push:skipped'
}

# 0 when the named head has to be proven from the worker copy: the run skipped
# `push`, or its status cannot be read and <url>'s repository is not
# established private. FM_CREW_STATE_NO_FORGE=1 establishes nothing. The answer
# is left in FM_DOD_NM_PUBLISHES (0 skipped, 1 pipeline pushes, 2 unreadable and
# not private), which fm_dod_accept_ship_done holds local so one acceptance call
# asks only once. FM_DOD_QUERY_TIMEOUT (seconds) is a read path's shorter bound
# on each query.
fm_dod_nm_worker_publishes() {  # <worktree> <url>
  local rc=${FM_DOD_NM_PUBLISHES:-}
  if [ -z "$rc" ]; then
    rc=0
    fm_dod_nm_push_skipped "$1" || rc=$?
    if [ "$rc" = 2 ] && [ "${FM_CREW_STATE_NO_FORGE:-0}" != 1 ] \
      && ( fm_pr_url_parse "$2" && [ "$FM_PR_PROVIDER" = github ] \
        && fm_pr_github_repo_private "$FM_PR_PATH" "${FM_DOD_QUERY_TIMEOUT:-15}" ); then
      rc=1
    fi
    FM_DOD_NM_PUBLISHES=$rc
  fi
  [ "$rc" != 1 ]
}

# 0 when the forge's head for a PR is the head the done names. In no-mistakes
# mode the pipeline pushes it, possibly with commits the worker clone never
# fetched. A worker that pushes from its own copy - direct-PR, or a run that
# skipped `push` - names that copy's HEAD, so a later unpushed commit is refused.
fm_dod_forge_head_is_named_head() {  # <mode> <worktree> <url>
  case "$1" in
    no-mistakes|'') ! fm_dod_nm_worker_publishes "$2" "$3" ;;
    *) return 1 ;;
  esac
}

# 0 when <url> is the task's recorded pr= and the forge holds its head:
# bin/fm-pr-check.sh recorded the forge's pr_head= for it in no-mistakes mode,
# or the merge poll recorded it merged (<state>/<id>.pr-poll-merge-notified,
# bin/fm-pr-lib.sh). That head is stored outside the worker copy even when
# this clone never fetched it or fleet sync pruned its branch after a squash
# merge. A recorded Gerrit change needs neither: its pr= is written only after
# the live published-tree check accepted it.
fm_dod_recorded_pr_on_forge() {  # <state> <id> <meta> <mode> <url> <worktree>
  local state=$1 id=$2 meta=$3 mode=$4 url=$5 wt=$6
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  [ "$(fm_dod_meta_value "$meta" pr)" = "$url" ] || return 1
  if [ -n "$(fm_dod_meta_value "$meta" pr_head)" ] && fm_dod_forge_head_is_named_head "$mode" "$wt" "$url"; then
    return 0
  fi
  ( fm_pr_url_parse "$url" \
    && { [ "$FM_PR_PROVIDER" = gerrit ] \
      || fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; } )
}

# 0 when <url> names a Gerrit change whose current patch set carries the tree of
# the worktree's HEAD. The revision is read live and bounded, because the server
# is the only place a refs/for/ push leaves it, and it must already be an object
# in the worktree - the publish that made it ran there - so a patch set pushed
# from elsewhere matches only once this copy holds it.
fm_dod_gerrit_change_carries_head() {  # <worktree> <url>
  local wt=$1 url=$2 revision head_tree revision_tree lib
  fm_pr_url_parse "$url" || return 1
  [ "$FM_PR_PROVIDER" = gerrit ] || return 1
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-pr-lib.sh"
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  revision=$(fm_run_timed 10 bash -c '
    . "$1"
    fm_pr_gerrit_read_revision "$2" "$3" || exit 1
    printf "%s\n" "$FM_PR_RECORD_REVISION"
  ' _ "$lib" "$FM_PR_HOST" "$FM_PR_NUMBER" 2>/dev/null) || return 1
  fm_pr_head_valid "$revision" || return 1
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || return 1
  revision_tree=$(git -C "$wt" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) || return 1
  [ -n "$head_tree" ] && [ "$head_tree" = "$revision_tree" ]
}

# 0 when the worker copy holds the result of its own passed no-mistakes run:
# the run's outcome is passed, passed-with-skips or passed-with-override (the
# passing set bin/fm-crew-state.sh reads), that pipeline owns no unreturned work (branch_sync.next_action.code is neither
# recover_custody nor continue_active_run) and HEAD's tree equals the tree of the
# pipeline's current head resolved in this copy. On a Gerrit project push is
# skipped, as on a public target, so a fix round's commits stay in the gate until
# custody is recovered, and a copy that publishes before recovering has a
# published head that agrees with its own unfixed HEAD - the publication check
# alone accepts it. Trees are compared rather than ancestry because the worker
# may reword messages, and a Gerrit publish stamps a Change-Id. An unreadable status refuses, as an unreadable
# change does. 1 when refused; stdout then holds a one-line reason.
fm_dod_nm_custody_returned() {  # <worktree>
  local wt=$1 out outcome code pipeline_head head_tree pipeline_tree
  if [ "${FM_DOD_NM_PUBLISHES:-}" = 2 ] \
    || ! out=$(fm_nm_run_checked "$wt" "${FM_DOD_QUERY_TIMEOUT:-15}" axi status) || ! printf '%s\n' "$out" | grep -q '^run:'; then
    printf '%s\n' "the no-mistakes run for this copy could not be read, so its fixes cannot be proven recovered"
    return 1
  fi
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    passed|passed-with-skips|passed-with-override) ;;
    *)
      printf '%s\n' "the no-mistakes run for this copy has outcome ${outcome:-(none)}, not a pass, so the published work is not validated"
      return 1 ;;
  esac
  code=$(fm_nm_branch_sync_nested "$out" next_action code)
  case "$code" in
    recover_custody|continue_active_run)
      printf '%s\n' "the no-mistakes run still holds this copy's branch (next action $code), so its fixes are not recovered into the published work"
      return 1 ;;
  esac
  pipeline_head=$(fm_nm_branch_sync_nested "$out" pipeline current_head)
  [ -n "$pipeline_head" ] || pipeline_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head_sha)")
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || head_tree=
  pipeline_tree=
  if fm_pr_head_valid "$pipeline_head"; then
    pipeline_tree=$(git -C "$wt" rev-parse --verify --quiet "$pipeline_head^{tree}" 2>/dev/null) || pipeline_tree=
  fi
  if [ -z "$head_tree" ] || [ -z "$pipeline_tree" ] || [ "$head_tree" != "$pipeline_tree" ]; then
    printf '%s\n' "this copy's HEAD does not carry the no-mistakes run's result ${pipeline_head:-(unknown head)}, so the pipeline's fixes are not in the published work"
    return 1
  fi
  return 0
}

# Refreshes <repo>'s remote-tracking refs from every remote except the local
# no-mistakes gate, which is a validation copy on this machine: fetching it
# would count work that no real remote holds. When <project> is given, its
# remotes are refreshed the same way after <repo>'s. In each repository origin,
# when there is one, is fetched first, then the other remotes. Each fetch is
# bounded to <seconds> (default 30) and is non-interactive. When <deadline>
# (epoch seconds) is given, each fetch is also bounded to an even share of the
# time left before it among the remotes still to fetch in both repositories,
# so one remote that hangs cannot take the time of the ones after it, <project>'s
# included; a remote whose turn comes after <deadline> is not fetched.
# --no-prune keeps a branch a remote has dropped visible whatever fetch.prune
# says, and the explicit refspec covers every branch even when a clone tracks
# only some of them.
# A fetch that fails, times out, or is not made only leaves the last-known refs
# in place; its remote is appended to FM_DOD_REFRESH_FAILED (", "-separated),
# with " (project clone)" after a <project> remote, so a refusal can say its
# verdict used those refs. Always returns 0.
# bin/fm-teardown.sh and the named-head gate below share this one refresh.
FM_DOD_REFRESH_FAILED=
fm_dod_refresh_remote_refs() {  # <repo> [<seconds>] [<deadline>] [<project>]
  local repo=$1 seconds=${2:-30} deadline=${3:-} project=${4:-} where dir label remote first rest remotes='' pending=0 bound left
  [ -n "$repo" ] && [ -d "$repo" ] || return 0
  for where in repo project; do
    dir=$repo
    [ "$where" = repo ] || dir=$project
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    first='' rest=''
    while IFS= read -r remote; do
      case "$remote" in
        ''|no-mistakes) continue ;;
        origin) first="$where origin"$'\n' ;;
        *) rest="$rest$where $remote"$'\n' ;;
      esac
      pending=$((pending + 1))
    done <<EOF
$(git -C "$dir" remote 2>/dev/null)
EOF
    remotes="$remotes$first$rest"
  done
  while read -r where remote; do
    [ -n "$remote" ] || continue
    dir=$repo label=''
    [ "$where" = repo ] || { dir=$project; label=' (project clone)'; }
    bound=$seconds
    if [ -n "$deadline" ]; then
      left=$((deadline - $(date +%s)))
      [ "$left" -le 0 ] || left=$(((left + pending - 1) / pending))
      [ "$left" -ge "$bound" ] || bound=$left
    fi
    pending=$((pending - 1))
    [ "$bound" -gt 0 ] \
      && GIT_TERMINAL_PROMPT=0 fm_run_timed "$bound" git -C "$dir" fetch --quiet --no-prune --no-tags --no-recurse-submodules \
        "$remote" "+refs/heads/*:refs/remotes/$remote/*" </dev/null >/dev/null 2>&1 \
      || FM_DOD_REFRESH_FAILED="$FM_DOD_REFRESH_FAILED${FM_DOD_REFRESH_FAILED:+, }$remote$label"
  done <<EOF
$remotes
EOF
  return 0
}

# 0 when <sha> is on a ref that survives the disposable worktree, read from the
# refs as they are now.
fm_dod_named_head_on_surviving_ref() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 mode=$3 sha=$4 gate_mirror='refs/remotes/no-mistakes/*'
  fm_dod_ref_contains "$wt" refs/remotes "$sha" "$gate_mirror" && return 0
  fm_dod_ref_contains "$project" refs/remotes "$sha" "$gate_mirror" && return 0
  [ "$mode" = local-only ] && fm_dod_ref_contains "$project" refs/heads "$sha"
}

# 0 when <sha> is reachable from a ref that survives the disposable worktree:
# any remote-tracking ref except the local no-mistakes gate mirror
# (refs/remotes/no-mistakes/*, which never leaves this machine), or - for
# local-only - heads in the project clone. The gate mirror does not count even
# after a refresh.
# In no-mistakes mode a run that does not skip `push` pushes from its own gate
# clone, so origin
# can hold a head that neither this copy nor the project clone has fetched.
# When the caller sets FM_DOD_REFRESH_REMOTES=1, a head those refs do not show
# triggers one fm_dod_refresh_remote_refs of the copy, and of the project clone
# when its git directory differs, bounded at 30 seconds per fetch, and is then
# checked again. When FM_DOD_REFRESH_DEADLINE (epoch seconds) is also set, the
# whole refresh, every fetch in both repositories together, ends by then, and
# none is made once it has passed. Without FM_DOD_REFRESH_REMOTES the check
# reads the refs as they are and makes no network call. FM_DOD_REFRESH_FAILED
# names any remote that could not be refreshed, including one left unfetched
# because the deadline had passed.
fm_dod_named_head_reachable_outside_worktree() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 deadline=${FM_DOD_REFRESH_DEADLINE:-} wt_common project_common separate=''
  FM_DOD_REFRESH_FAILED=
  fm_dod_named_head_on_surviving_ref "$@" && return 0
  [ "${FM_DOD_REFRESH_REMOTES:-0}" = 1 ] || return 1
  case "$deadline" in
    0*|*[!0-9]*) return 1 ;;
  esac
  if [ -n "$project" ] && [ -d "$project" ]; then
    wt_common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || wt_common=
    project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || project_common=
    if [ -n "$project_common" ] && [ "$project_common" != "$wt_common" ]; then
      separate=$project
    fi
  fi
  fm_dod_refresh_remote_refs "$wt" 30 "$deadline" "$separate"
  fm_dod_named_head_on_surviving_ref "$@"
}

# 0 when <line> is not a ship done: to gate, when the task's meta records
# forge=external and fm_dod_accept_external_review_done accepts it, when it
# names the task's recorded PR whose head the forge holds, when it names a
# Gerrit change whose current patch set carries the worker copy's HEAD tree, or otherwise when its named
# head - the worker copy's HEAD - is reachable outside that disposable copy. A
# published-for-review report that names no Gerrit change is refused.
# There is no free-text SHA scan: a SHA that happens to appear in the note is
# not the named head. 1 when
# the claim is refused; stdout then holds a one-line reason and no other
# output. <state> <id> <meta> supply pr=,
# pr_head=, and the merge-notified marker; <meta> may be a captured copy
# (bin/fm-fleet-snapshot.sh), so the marker is read from <state>.
fm_dod_accept_ship_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta> [control-locked|meta-locked] [<pinned-meta-copy>]]
  local kind=$1 mode=$2 wt=$3 project=$4 line=$5 state=${6:-} id=${7:-} meta=${8:-} url sha gerrit captured='' FM_DOD_NM_PUBLISHES=''
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 0
  if [ "$mode" = local-only ] && [ -n "$meta" ]; then
    captured=$(cat "$meta") || return 1
    if [ "$(fm_dod_meta_value "$meta" worktree)" != "$wt" ] \
      || [ "$(fm_dod_meta_value "$meta" project)" != "$project" ]; then
      printf '%s\n' 'local-only task identity changed before readiness could be recorded'
      return 1
    fi
  fi
  if [ -n "$meta" ] && [ "$(fm_dod_meta_value "$meta" forge)" = external ]; then
    fm_dod_accept_external_review_done "$wt" "$project" "$line" "$meta"
    return
  fi
  if url=$(fm_dod_pr_url_from_done_note "$(status_line_note "$line")") \
    && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url" "$wt"; then
    return 0
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    printf '%s\n' "named head cannot be verified: worktree missing"
    return 1
  fi
  if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s\n' "named head cannot be verified: worktree is not a git copy"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
    printf '%s\n' "named head could not be resolved"
    return 1
  }
  gerrit=0
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = gerrit ] && gerrit=1
  if [ "$gerrit" = 0 ] && fm_dod_note_reports_published_change "$(status_line_note "$line")"; then
    printf '%s\n' "the published-for-review report does not name a Gerrit change in the canonical https://<host>/c/<project>/+/<number> form"
    return 1
  fi
  case "$mode" in
    no-mistakes|'')
      if [ "$gerrit" = 1 ] || fm_dod_nm_worker_publishes "$wt" "$url"; then
        fm_dod_nm_custody_returned "$wt" || return 1
      fi ;;
  esac
  if [ "$gerrit" = 1 ]; then
    if fm_dod_gerrit_change_carries_head "$wt" "$url"; then
      return 0
    fi
    printf '%s\n' "named head $sha is not the published content of $url: the change's current patch set does not carry this copy's HEAD tree, or it could not be read"
    return 1
  fi
  if fm_dod_named_head_reachable_outside_worktree "$wt" "$project" "$mode" "$sha"; then
    if [ "$mode" = local-only ] && [ -n "$meta" ]; then
      if [ -z "$state" ] || [ -z "$id" ] \
        || ! fm_dod_pin_local_done_head "$state" "$id" "$meta" "$sha" "$captured" "${9:-}" "${10:-}"; then
        printf '%s\n' "local-only done head could not be recorded or differs from the recorded head; revised work requires a new task/approval record"
        return 1
      fi
    fi
    return 0
  fi
  if [ -n "$FM_DOD_REFRESH_FAILED" ]; then
    printf '%s\n' "named head $sha is unreachable outside the worker copy; could not refresh remote: $FM_DOD_REFRESH_FAILED, so this verdict used the last-known refs and the work may be there; retry once the remote is reachable"
    return 1
  fi
  printf '%s\n' "named head $sha is unreachable outside the worker copy"
  return 1
}
