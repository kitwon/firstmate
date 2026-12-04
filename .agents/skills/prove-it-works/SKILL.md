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
The request returns the absolute shared `result_file`, immutable `evidence_snapshot`, `generation`, and `fingerprint` for the exact candidate.
For the first generation (`needs_reviewer_assign: true`), run `bin/fm-prove-it-works.sh preflight <project> --project-dir <dir> --role reviewer`, spawn one fresh independent reviewer, and bind it with `bin/fm-prove-it-works.sh assign-reviewer <task-id> --reviewer-id <reviewer-id>`.
Use the request’s `reviewer_invocation` to open `/go-pikachu` with the same absolute path the implementer used.
Pass the request metadata, including `reviewer_contract`, and the assigned reviewer ID, and confirm the saved request and assignment to the implementer so the default `after_request` checklist can proceed.
The reviewer reads `reviewer_contract` before judging; that absolute path is the authoritative reviewer instruction when the skill name does not resolve in the reviewer session.
After initial assignment, routine findings (`deliver --direction to-implementer`) and resubmissions (`request` followed by `deliver --direction to-reviewer`) flow directly between workers through the existing durable steering inbox (`bin/fm-send.sh`).
If a review record is saved before delivery completes, run `bin/fm-prove-it-works.sh reconcile <task-id>` to retry the exact same saved message.
If the original reviewer cannot resume after a restart, restore the independent reviewer role from the durable artifacts, rebind it with `assign-reviewer`, and pass the replacement the receipt’s `reviewer_contract`.
The reviewer uses `knock-off` and the description coverage check below to check the submitted snapshot and actual artifacts against intent and feature behavior, then follows the correction rule below for any presentation mismatch.
Before the first request and before every resubmission, the implementer runs the brief's pre-submission self-check: it compares the final artifact with the task intent, the authoritative reference the task names, and the acceptance rows it is about to submit.
The reviewer verifies that self-check rather than repeating it, so a row that already has independent evidence for the same input, scope, and environment keeps that evidence with a trace to the revision and artifact that proved it.
An affected or uncertain row needs fresh independent evidence for the current revision, and a reused row never counts as new evidence for a changed input, scope, or environment.
Reuse never creates a second evidence store: the trace lives in the row, and the original proof stays immutable in its generation snapshot.
The reviewer appends findings and the verdict under `## Reviewer verdict` in the shared artifact, preserving earlier verdicts.

### PR-description coverage

The reviewer checks the PR description against the task, not only against the submitted acceptance rows: derive the in-scope cases and their boundary controls from `## Why`, the accepted scope, and the behavior the diff affects, then compare that case set with the feature claims and evidence in the pinned final description.
Deriving those cases is a coverage check, not a repeat of the implementer's execution.
Each derived case needs a visible result in the description plus a traceable artifact or exact check, an accurate scope and environment, and an explicit disposition when it is blocked or excluded.
Open every linked artifact and confirm it depicts the claimed feature and scenario; check the final rendered description and its images where accessible, and record which proof was verified from its contents and which depends on a signed-in or rendered surface the reviewer could not see.
A different feature’s screenshot, an inaccessible or mismatched artifact, a generic count, a claimed pass with no executed case, or a required case the description omits cannot earn a passing PR-description review.
A case whose own evidence shows the claimed behavior does not hold takes the ordinary fail or blocked disposition; a truthful disclosure never turns an uncovered required case into a pass.
Screenshots are required only where the feature or task calls for visual proof, and the reviewer does not invent exclusions, a universal test matrix, or a mechanical body parser; the case set follows the intent and affected behavior.
Use the existing stages: `pr_body` for a description that misstates or omits a derived case, `acceptance_evidence` for proof that is missing or does not exercise the case, and `intent_scope` for a case set that departs from the accepted scope.
When independently sufficient proof already establishes a case, the reviewer may correct the description presentation and re-pin under the correction rule below; otherwise the missing proof keeps the ordinary fail or blocker path.

### Corrections by the assigned reviewer

Correct presentation in the mutable `result.md` and existing Bitbucket PR description when inspection already proves the facts for the submitted source and destination.
Examples include fixing template headings, pointing an Artifact cell at an inspected artifact, mapping a feature claim to proof the reviewer independently inspected, and replacing a stale pending check with its independently verified exact-revision result.
Keep source files, commits, merge, and deployment outside this authority.
Send code findings and missing or unverified proof through the ordinary fail or blocker path, including any gap that remains after a presentation correction.

Before editing, compare the current result and live PR with the assigned generation, including both branch revisions and the description, and stop if another submission or edit intervened.
Preserve all snapshots and prior verdicts.
For a description correction, follow `bitbucket-axi`'s description-only update procedure and save a fresh `pr view --json` readback for the final Markdown and rendered HTML checks.
Use the reviewer correction form of `request` in `bin/fm-prove-it-works.sh --help` with the original generation and assigned reviewer ID.
In the correction note, record each change and cite its supporting artifact or exact-revision check.
Use the returned generation and fingerprint, rerun `knock-off` on that snapshot and final PR body, and revalidate affected rows.
Record the verdict for that generation as the same reviewer, without sending the presentation correction to the implementer for resubmission.
Recommend `pass` when the independent implementation review, acceptance evidence, required CI, AI review and final PR presentation pass, including after a reviewer correction.

## Verdicts, rounds, and readiness

Use `bin/fm-prove-it-works.sh --help` for the append format and command that records a verdict against its generation and fingerprint.
Stale verdicts for earlier generations are recorded as historical evidence only and never alter readiness.
When a `fail` verdict arrives, the reviewer sends one consolidated set of actionable findings directly to the implementer unless `escalated` is `true` (default limit of 10 task rounds and 10 per stage reached), in which case Firstmate escalates to the captain while preserving the PR and evidence.
When a `pass` verdict arrives, run `bin/fm-prove-it-works.sh check-ready <task-id> --worktree <worktree>` to run native `bitbucket-axi pr watch` for supported selectors (rechecking the returned head and selector against the frozen candidate), resolve the current AI review signal and all bot threads, and recheck that the candidate still matches.
Only when `check-ready` returns `ready: true` may Firstmate arm `bin/fm-pr-check.sh <task-id> <pr-url>`, park or retain the reviewer through landing, and report the PR ready to the captain for manual Bitbucket landing.
Any source push, destination advance, description edit, evidence change, or superseding required build invalidates readiness and requires a fresh check.

## AI review evidence

A policy with a `commit_status` AI review signal records review evidence per frozen revision in the review state rather than per generation, because re-pinning the same source commit reuses one review.
Run `bin/fm-prove-it-works.sh ai-review <task-id>` to read the current signal and record the durable assessment; it reports `not_requested`, `waiting`, `externally_blocked`, `observed`, or `substituted`, and exits non-zero until the revision has real review evidence.
It never posts, approves, or merges anything on the forge.
Post at most one documented review request per revision, and record it with `ai-review --requested-with <comment-or-request-id>`; the command refuses a second, different request for the same revision instead of asking the bot again.
`waiting` is bounded by `ai_review.wait_seconds` (default 30 minutes) and needs no worker sleep loop: the declared wait, the ordinary supervision recheck, or the next review report resumes the assessment.
After the deadline the status becomes `externally_blocked`, and the only resolutions are a real review that names the exact revision (`observed`) or an independent reviewer substitute recorded with `ai-review-substitute <task-id> --generation <N> --reviewer-id <reviewer-task-id> --authority <who allowed it> --range <base>..<head> --evidence <absolute path> --worktree <dir>` under existing authority with verifiable evidence.
A reconcile-only run never satisfies the exact revision, and `check-ready` rejects it with a reason that names the status and the deadline.
A signal read failure reports the read failure rather than an external block.
`ai_review.informational_markers`, `ai_review.resolution_markers`, and `ai_review.reconcile_markers` are the project policy's declaration of its bot's message conventions; without them every bot comment with no human reply blocks readiness.
An actionable bot finding is fixed silently, with no public reply: commit the fix, record the fixing revision and its proof in that finding's row of the existing result, and let the forge carry the disposition.
Where the project's policy lets its bot post an exact-revision resolution notice, that notice is the disposition and needs nothing further from the worker.
Otherwise read that thread with `bitbucket-axi api GET /repositories/<workspace>/<repo>/pullrequests/<id>/comments/<comment-id>` and, when it carries no resolution yet, resolve it with `bitbucket-axi api POST /repositories/<workspace>/<repo>/pullrequests/<id>/comments/<comment-id>/resolve`; `check-ready` reads that comment's own resolution record, so a resolved thread clears the finding.
Post a public reply only for a finding deliberately left unfixed, naming the reason, and leave that thread open so the disposition stays visible.

## Cleanup and closure

Treat a closed (`DECLINED` or `SUPERSEDED`) Bitbucket PR as distinct from a merged PR and preserve unlanded implementation work.
Only after observing the PR merged on Bitbucket does Firstmate run ordinary teardown for the task and its subordinate reviewer.
