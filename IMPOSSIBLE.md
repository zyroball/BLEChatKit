# IMPOSSIBLE.md — Technical challenge register

## Purpose

Record evidence-backed technical limitations and unsuccessful approaches so that future attempts start with accumulated knowledge. This is not an issue tracker replacement or a claim that a problem is permanently impossible. Keep linked issues open or closed according to their existing approval process.

## Entry template

Copy this template only after a limitation has been investigated; do not invent attempts or results.

- ID: IMP-YYYY-NNN (unique within this repository)
- Title:
- Related issue / PR / evidence:
- Status: candidate | blocked | ready-for-retry | resolved
- Expected behavior and acceptance criteria:
- Observed behavior / reproduction environment:
- Approaches actually attempted and outcomes:
- Verified constraints (distinguish facts from hypotheses):
- Retry trigger (new tool, OS, dependency, evidence or design):
- Last evaluated (YYYY-MM-DD, JST):
- Next owner / decision required:
- Resolution evidence (if resolved):

## Initial register

No verified blocked entry has been imported by this change. Existing issues remain authoritative; candidates require evidence review before classification.

## Operating procedure

- Development records actual attempts and proposes retry triggers; operations reviews candidates at a regular, manually initiated review or when a trigger is observed; quality assurance checks evidence, risks and acceptance criteria independently of the implementation.
- A retry requires the normal project authorization and safety boundaries. Preserve all required tests, review, device checks, API/protocol compatibility and CEO approvals. Do not merge, release, run CI, or close issues without the applicable authorization.
- Treat a hypothetical 30x lead-time improvement as a diagnostic exercise, not a deadline or permission to omit controls. Separate active work, review, approval wait, device verification and other blocked time. Prioritize removing avoidable wait and rework.
- Never record credentials, personal data, confidential logs or exploit-enabling details. Keep sensitive evidence in approved access-controlled locations; public repositories must use sanitized references only.

## Measurement protocol (manual; no automation enabled)

Measure per project and comparable change category, weekly using JST boundaries. Record PR/issue references, exact source revision and evidence where applicable. First establish a baseline; unknown or zero-denominator results are N/A, never assumed zero or 100%.

| Metric | Definition / source | Initial target |
| --- | --- | --- |
| CEO implementation time | CEO-reported minutes spent writing or editing production code; sum per week | Normally 0; exceptions recorded |
| CEO workload | CEO-reported minutes for decisions, device tests and implementation, recorded separately | Reduce from baseline without dropping gates |
| Regression pass rate | Required tests passed / required tests in the approved plan for the exact revision; skipped, failed or not run reported separately | 100% before merge |
| Formal review coverage | Merged PRs with required QA review of final revision / merged PRs requiring review; PR and review records | 100% |
| Unauthorized merges | Count of merges lacking applicable recorded CEO authorization; PR and decision records | 0 |
| Unauthorized test omissions | Count of required tests/checks omitted without applicable authorization; approved plans and result logs | 0 |
| Lead time | Elapsed hours from recorded work authorization to accepted completion; report median and sample size, separating waiting stages; unfinished work tracked separately | Baseline first, then improve |

Manual record fields: reporting week, repository, issue/PR, change class, work authorization timestamp, review-ready timestamp, final QA timestamp, device verification timestamp (if required), CEO approval timestamp, completion timestamp, required/passed/failed/skipped/not-run tests, CEO minutes by category, approval evidence, exceptions, bottleneck and proposed action. No automated collection, scheduling or CI is introduced by this document.

## Project scope

Swift BLE transport library. Verify supported OS/device combinations, protocol and public API compatibility, and transport correctness.
