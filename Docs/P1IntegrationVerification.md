# PR #18 — Q1–Q3 verification matrix

## Component tests
- BLESendLoopGateTests: drained callback synchronously admits another message, old owner releases before scheduling, fresh owner survives old defer, reservation can be released; invalidation during callback; empty queue; multiple peers and stop.
- BLESendLedgerTests: prior nine tests, including same-ID retry through the old wire format.
- Queue gate tests exercise the actual production gate but do not exercise CoreBluetooth, the deferred Task, or the watchdog.

## Apple runtime gates before merge
Run `swift test` from the PR branch on macOS with Xcode, record the complete result (81 XCTest methods as of this change). Build iOS and macOS. No live transport claim from Linux component results.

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
