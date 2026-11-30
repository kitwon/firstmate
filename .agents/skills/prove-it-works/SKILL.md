---
name: prove-it-works
description: >-
  Load when registering, spawning, supervising, reviewing, or landing a task in prove-it-works delivery mode, or on a review request or reviewer verdict for that mode.
user-invocable: false
metadata:
  internal: true
---

# Prove-it-works mode

Firstmate owns the `prove-it-works` mode, its preflight, initial reviewer allocation, escalation on blockers or round limits, and the ready handoff.
Routine findings and resubmissions go directly between the implementer and reviewer through their durable steering inboxes, with `bin/fm-prove-it-works.sh` owning policy validation, candidate snapshots, generation binding, round accounting, same-message delivery replay, native `pr watch` verification, and live readiness checks.

## Preflight and intake

Run `bin/fm-prove-it-works.sh preflight <project> --project-dir <dir> --role implementer` before spawning an implementation worker.
Pass `--checklist-timing pre_request` when the task explicitly opts into executing the full acceptance checklist before the first review request; the default is `after_request`.
A failed preflight names the missing prerequisite and who can resolve it, and leaves the task in `prove-it-works` mode with its work preserved.
Initialize the durable review record with `bin/fm-prove-it-works.sh init <task-id> --project <project> --project-dir <dir>` when the task is created.
Pass the resolved policy JSON to the assigned workers in `## Firstmate spec`.

## Review requests and direct worker-to-worker rounds

When the implementation worker reports `done: review requested for PR <url>`, run `bin/fm-prove-it-works.sh request <task-id> --pr-url <url> --worktree <worktree>`.
That command verifies a clean local revision matching the remote Bitbucket PR source, snapshots `data/<task-id>/result.md` and the full PR description, and returns the generation number.
For the first generation (`needs_reviewer_assign: true`), run `bin/fm-prove-it-works.sh preflight <project> --project-dir <dir> --role reviewer` and spawn one fresh independent reviewer with `knock-off` and `pr`, then bind it with `bin/fm-prove-it-works.sh assign-reviewer <task-id> --reviewer-id <reviewer-id>`.
After initial assignment, routine findings (`deliver --direction to-implementer`) and resubmissions (`request` followed by `deliver --direction to-reviewer`) flow directly between workers through the existing durable steering inbox (`bin/fm-send.sh`).
If a review record is saved before delivery completes, run `bin/fm-prove-it-works.sh reconcile <task-id>` to retry the exact same saved message.
If the original reviewer cannot resume after a restart, restore the independent reviewer role from the durable artifacts and rebind it with `assign-reviewer`.
The reviewer never edits implementation files, pushes, edits the PR, or merges; it writes its independent `data/<task-id>/verification.md` and records `pass`, `fail`, `blocked`, or `inconclusive` with the generation number and failed stages.

## Verdicts, rounds, and readiness

Record every reviewer verdict with `bin/fm-prove-it-works.sh verdict <task-id> --generation <N> --reviewer-id <reviewer-id> --outcome <pass|fail|blocked|inconclusive> [--failed-stages <stages>]`.
Stale verdicts for earlier generations are recorded as historical evidence only and never alter readiness.
When a `fail` verdict arrives, the reviewer sends one consolidated set of actionable findings directly to the implementer unless `escalated` is `true` (default limit of 10 task rounds and 10 per stage reached), in which case Firstmate escalates to the captain while preserving the PR and evidence.
When a `pass` verdict arrives, run `bin/fm-prove-it-works.sh check-ready <task-id> --worktree <worktree>` to run native `bitbucket-axi pr watch` for supported selectors (rechecking the returned head and selector against the frozen candidate), re-read the live PR, resolve superseding pipeline attempts, and inspect all bot comment pages and replies.
Only when `check-ready` returns `ready: true` may Firstmate arm `bin/fm-pr-check.sh <task-id> <pr-url>`, park or retain the reviewer through landing, and report the PR ready to the captain for manual Bitbucket landing.
Any source push, destination advance, description edit, evidence change, or superseding required build invalidates readiness and requires a fresh check.

## Cleanup and closure

Treat a closed (`DECLINED` or `SUPERSEDED`) Bitbucket PR as distinct from a merged PR and preserve unlanded implementation work.
Only after observing the PR merged on Bitbucket does Firstmate run ordinary teardown for the task and its subordinate reviewer.
