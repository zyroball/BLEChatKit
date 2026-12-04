# PR #18 — Q1–Q3 verification matrix

## Component tests
- BLESendLoopGateTests: drained callback synchronously admits another message, old owner releases before scheduling, fresh owner survives old defer, reservation can be released; invalidation during callback; empty queue; multiple peers and stop.
- BLESendLedgerTests: prior nine tests, including same-ID retry through the old wire format.
- Queue gate tests exercise the actual production gate but do not exercise CoreBluetooth, the deferred Task, or the watchdog.

## Apple runtime gates before merge
Run `swift test` from the PR branch on macOS with Xcode, record the complete result (85 XCTest methods on the CEO-verified head; 91 planned methods after the six residual tests). Build iOS and macOS. No live transport claim from Linux component results.

| Scenario | Acceptance |
|---|---|
| Peripheral queue drained callback enqueues a second message | Second reservation and queue accepted; watchdog armed before deferred drain; second message reaches exactly one terminal notification; no pending reservation |
| Queue drained callback stops or unsubscribes | Old gate owner cannot resume; old defer cannot clear replacement owner; old reservations reach one terminal event |
| Deferred drain under backpressure | No busy loop; watchdog or ready-to-update callback ends or resumes send; release on timeout |
| Unsubscribe, stop, Bluetooth OFF, Central disconnect | Route Ready state removed before failure callback; a still-valid alternate route remains Ready except during manager stop |
| NotReady callback or failure callback calls start/stop | No overlapping teardown and startup; last synchronous lifecycle request takes effect; no stale Ready |
| Same-ID application retry, including lost ACK | Stable wire UUID, no duplicate delivery inside legacy dedup window, old timer cannot terminate new reservation |
| ACK loss, late ACK, old ATT write, old service callbacks | No new regressions in both directions; documented old-protocol limits unchanged |
| Capacity limits, mixed ACK/data, multiple peers | Data budget and ACK budget independent; release after terminal events; 2001 sequential sends do not exhaust completed history |
| Mixed versions and BLE Messenger | iPhone 13 mini ↔ iPhone X; iPhone ↔ Mac; old↔new versions; text, image, audio, encryption and group flows; existing UI and notification behavior unchanged |

## Residual scope
Real CoreBluetooth callbacks, manager lifecycle and alternate-route reentry require integration testing. The legacy protocol cannot distinguish two ACK generations for the same message ID after final submission; the same ID must denote the same logical content. Dedup is bounded by the receiver's existing history. Keep these limitations tracked; no wire format change. No merge, release or production app integration before separate approval.

## CEO-approved runtime evidence (2026-12-04, JST)
Verified code head: `cbd2ce302cc7d1ea18a480534a71a8c3c500cfef`; both isolated iPhone/Mac test applications' Package.resolved pins matched this revision and branch. macOS swift test: 85/85, zero failures; iOS/macOS build success reported by CEO. These results are for the old verified head, not the subsequent residual-work commits.

| STEP | Evidence | Result |
|---|---|---|
| 6-1–3 | iPhone 13 mini → MacBook Air, 200,000 bytes × 3, ABC order, integrity true; repeated after Bluetooth OFF/ON | Pass |
| 7-1/2 | Bluetooth OFF before ACK, 3 distinct failed sends, NotReady before failure; recovery after ON, 600KB, 3 ACKs | Pass |
| 7-3 | 3 retries × 3 messages, 3 final failures, exactly 3 receiver deliveries; suppression A4 B4 C3 | Partial: 11/12 suppressed ACKs |
| 7-4 | ACK enabled, test apps restarted, 600KB integrity and ACK 3/3 | Pass (not same-link recovery) |
| 8-1 | Notification disabled → Central NotReady → app NotReady → disconnecting → 3 failures → disconnected | Pass |
| 8-2 | Bluetooth OFF/ON, no app restart, 600KB and 3 ACKs | Pass with intervention; no immediate automatic reconnect observed |
| 8-3 | Same-ID reentry from failure callback, all 3 ready=false and accepted=false | Pass for unavailable route only |
| 9 | Both Package.resolved pins matched approved head | Pass |

Evidence summarized in PR #18 comment 7401261289. No raw device identifiers or private logs published.

## Residual development and test boundaries
- `BLEResidualIntegrationTests`: six additional tests, expected total 91. Three drive actual BLEChatManager, Central queue admission, shared ledger and common post-identity notification-state helper via offline transport instances. The alternate physical Peripheral send boundary is substituted with real shared-ledger reservation; radio writes, CoreBluetooth characteristic identity, actual OS error and actual cancel callback remain untested. Other three test duplicate expiry crossing, peer/invalid packet isolation and 1000-entry eviction.
- Notification error and disable branches share the same production helper called after current-characteristic validation. Five service/characteristic discovery failures now remove Ready before the terminal callback (related #6). Stale service callback identity and didConnect/didFailToConnect races remain out of scope and require follow-up; order alone does not prove stale callback safety.
- ACK suppression timing from CEO logs (seconds relative to first advertisement, approximate): A initial 43.46 / final 337.35 (293.89s), B initial 74.31 / final 371.97 (297.66s), C initial 105.74 / second retry 305.00 (199.26s); third retry last-chunk receipt not logged. Approximate 100s retry cycle puts C's final retry near the original 300s history boundary. Fixed expiry can discard the prefix and buffer only the suffix, reproducing missing final ACK without a duplicate delivery. This is a reproducible defect and plausible explanation, not proof of the particular radio event. Both receive paths now renew an existing completed key on a valid duplicate, expire after 300s inactivity, cap at 1000, public lookup read-only. Old peers keep original behavior. No wire change.
- Linux Swift 6.2.1 isolated harness: actual Assembler source git blob bd8548a3971c93d78c69ba95bb23d0eee9fd3e8d verified against GitHub, packet source transcription (not exact blob), minimal error enum. 5/5 scenarios passed: fixed-window mechanism, renewal/expiry, peer isolation/invalid packet, history cap, 3 retry cycles. Not the Apple XCTest suite; no claim of full 91 success or real CoreBluetooth verification.
- Reconnect: the library exposes explicit connect(to:) and scan uses AllowDuplicatesKey=false; didDisconnectPeripheral publishes state and failure, does not initiate a new connect. The test app did not produce a new connection until OFF/ON. Cause in the test app is not proven. Do not silently change explicit disconnect policy into automatic reconnect; consider caller-driven retry on disconnected state with bounded backoff and stop/manual-disconnect cancellation. Documented as open verification/design, not fixed in this PR.
- Discovery logging first-stage work is isolated to #20 / draft PR #21. It preserves discovery delegate cadence; callback coalescing requires compatibility design and A/B CPU measurement.
- Final QA gate: review this new head; run all 91 tests and Apple builds on the exact new commit. Revalidate affected ACK loss path (both directions if possible), 12/12 suppression or investigate discrepancies, no duplicate deliveries; assess offline integration versus actual OS error/alternate route. Separate CEO decision for additional isolated device testing as necessary. No main merge, existing product integration or release; #1–#3 remain open.
