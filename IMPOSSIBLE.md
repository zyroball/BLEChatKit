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

### Reporting period and ownership (P3-1)

A reporting week is Monday 00:00 JST inclusive to the following Monday 00:00 JST exclusive (UTC+09:00). Record timestamps with offset and use half-open intervals; split intervals at week boundaries. Report by repository and comparable change class; publish sample size, coverage and baseline before claiming improvement.

Operations owns the private manual register and weekly reconciliation; development records work and test evidence, QA verifies the final revision and required checks, and the CEO confirms their own time and applicable decisions. Store raw records and decision evidence only in an existing CEO-approved access-controlled location; if none is designated, do not persist sensitive records or begin formal KPI collection until it is. Public repositories contain only sanitized technical summaries and approved public references: no internal decisions, individual work times, private issue references, customer data, credentials or confidential logs. No new storage service, automation, scheduled execution or API access is authorized.

A work item starts at its recorded work authorization and completes at accepted completion: for a merge-required item, the actual authorized merge after all gates; for a non-merge item, the recorded acceptance by the authorized decision maker after all required checks. A draft PR or provisional review is not completion. Assign completed items to the week of completion; separately track open-item age and work in progress at week end. Reopened items retain original records and separately identify rework and the new acceptance event; do not silently reset lead time. Merges are counted in their merge week.

### Time and bottleneck measurement (P2-1)

For each work item record start/end timestamps, actor/role (private), category, status, reason and evidence for each observed interval. Categories are implementation, rework, active QA review, active device verification, other active work, waiting for QA, waiting for CEO approval, waiting for device availability, and other blocked/waiting time. Record a concrete reason for waiting; gaps without reliable evidence are unknown, not zero or inferred active work.

Elapsed lead time = accepted-completion timestamp minus work-authorization timestamp, including nights and waiting. For elapsed-time breakdown, divide the item timeline at every observed interval boundary; assign each segment once to its documented critical-path state, even when work overlaps. Mark concurrent unresolved/ambiguous states as mixed/unknown; retain original intervals for audit. Sum disjoint segments including unknown to equal elapsed lead time. Separately compute person-minutes from actual human active intervals, taking the union of overlapping intervals per person across projects before summing; allocate shared time once by documented attribution or mark unallocated. Do not treat AI processing time or unattended waits as human effort. Record AI/task elapsed time separately only when observed. Missing endpoints, attribution or coverage make the affected metric N/A or explicitly partial; report known durations and unknown coverage separately, never extrapolate as fact.

Example (synthetic, not actual results): 09:00 authorization, implementation 09:00–09:20, QA wait 09:20–09:30, QA 09:30–09:40, CEO approval wait 09:40–10:00, acceptance 10:00. Lead time is 60 minutes; active elapsed 30 and waiting 30. A second contributor working during 09:10–09:20 does not increase elapsed lead time; verified person-minutes can increase.

### Evidence and gate integrity (P2-2)

Before work begins or before the applicable verification phase starts, record the approved scope, required test/check IDs and required QA/device/CEO gates, criteria, plan version, owner and authorization reference. Freeze the denominator before results are evaluated. Preserve append-only plan revisions with reason, old/new scope, time and applicable approval; do not remove failed, skipped or unknown checks retrospectively to improve KPI results. Report original and revised scope/results side by side if a legitimate prospective change is approved. No plan amendment or KPI exception overrides existing project prohibitions.

Bind each test/check outcome and formal QA decision to the exact final head SHA (and tested configuration/environment). After a revision change, previous evidence is historical unless an existing approved verification rule explicitly permits reuse; record the rule and rationale. Required tests use mutually exclusive outcomes passed, failed, skipped, not run, or unknown; only passed contributes to numerator. Unknown plan/denominator yields N/A; known denominator with missing outcomes counts those outcomes as unknown, not passed. Zero required tests is N/A, not 100%; a documentation-only plan must be classified under existing approval rules, not assumed exempt.

For review coverage, pre-identify PRs requiring formal QA; retain the denominator, classify missing/stale/unknown evidence separately, and count only valid final-revision reviews. For merge and omission compliance, classify each applicable event as authorized, unauthorized or unknown from verifiable evidence; report totals and unknowns separately. A zero known-violation count with unknown evidence is not verified compliance. Do not report a 100% compliant week when scope or evidence is incomplete.

Development speed, KPI targets, general work authorization and exception fields never authorize omission of mandatory tests, formal review or required real-device verification. Existing CEO decision rights and prohibitions remain in force; merge, CI execution, release, issue closure, live API access, real data persistence, scheduling, paid commitments and real orders require the applicable separate authorization wherever restricted. This document does not grant any of those permissions.

### KPI definitions

| Metric | Definition / source | Initial target |
| --- | --- | --- |
| CEO implementation time | Verified CEO-reported person-minutes spent on production-code edits per week; deduplicate overlapping intervals | Normally 0; exceptions recorded |
| CEO workload | Verified CEO person-minutes for decisions, verification, implementation and other active work, separately categorized | Reduce from baseline without dropping gates |
| Regression pass rate | Passed required test IDs / frozen required test IDs for the final SHA; report all five outcomes and scope changes | 100% of applicable required tests before merge |
| Formal review coverage | Merged PRs with valid required QA review of final revision / merged PRs requiring review; report missing, stale and unknown evidence | 100% |
| Unauthorized merges | Count verified unauthorized merges; separately report authorized and unknown counts and total examined | 0, with complete evidence |
| Unauthorized test omissions | Count verified unauthorized omissions of required checks; separately report authorized, unknown and total examined | 0, with complete evidence |
| Lead time | Median elapsed hours of accepted items, with sample size, unknowns, work class and waiting-stage breakdown; separately report open-item age | Baseline first, then improve |

Manual record fields (private): reporting week, repository, issue/PR, change class, scope/plan version and history, required IDs and gates, authorization reference, final SHA/environment, work authorization and accepted-completion timestamps, interval records (start/end/actor/category/reason/evidence), review/device/CEO gate evidence, per-check outcomes, compliance classifications, CEO person-minutes by category, unknown coverage, exceptions, bottleneck and proposed action. No automated collection, scheduling or CI is introduced by this document.

## Project scope

Swift BLE transport library. Verify supported OS/device combinations, protocol and public API compatibility, and transport correctness.
