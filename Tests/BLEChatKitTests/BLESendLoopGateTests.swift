import XCTest
@testable import BLEChatKit

final class BLESendLoopGateTests: XCTestCase {
    func testReentrantEnqueueSchedulesAfterOwnerReleased() async throws {
        try await MainActor.run {
            let gate = BLESendLoopGate(), ledger = BLESendLedger()
            let peer = UUID(), id = UUID()
            let owner = try XCTUnwrap(gate.begin(peer: peer))
            var queued = false, resumed = false
            gate.notifyDrained(peer: peer, token: owner, notify: {
                // Mirrors sendChunked admission in the drained delegate.
                do {
                    try ledger.reserve(message: id, wire: id, peer: peer, bytes: 5)
                    queued = true
                } catch {
                    XCTFail("Unexpected reservation error: \(error)")
                }
                XCTAssertNil(gate.begin(peer: peer))
            }, hasPending: { queued }, resume: {
                resumed = true
                XCTAssertFalse(gate.owns(peer: peer, token: owner))
            })
            XCTAssertTrue(resumed)
            let next = try XCTUnwrap(gate.begin(peer: peer))
            gate.end(peer: peer, token: owner)
            XCTAssertTrue(gate.owns(peer: peer, token: next))
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            gate.end(peer: peer, token: next)
            XCTAssertEqual(ledger.reservedBytes, 0)
        }
    }

    func testInvalidationDuringCallbackDoesNotResumeOldOwner() async throws {
        try await MainActor.run {
            let gate = BLESendLoopGate(), peer = UUID()
            let old = try XCTUnwrap(gate.begin(peer: peer))
            var next: UUID?
            gate.notifyDrained(peer: peer, token: old, notify: {
                gate.invalidate(peer: peer)
                next = gate.begin(peer: peer)
            }, hasPending: { true }, resume: { XCTFail("stale owner resumed") })
            gate.end(peer: peer, token: old)
            XCTAssertTrue(gate.owns(peer: peer, token: try XCTUnwrap(next)))
        }
    }

    func testNoPendingWorkDoesNotSchedule() async throws {
        try await MainActor.run {
            let gate = BLESendLoopGate(), peer = UUID()
            let owner = try XCTUnwrap(gate.begin(peer: peer))
            var notified = 0
            gate.notifyDrained(peer: peer, token: owner, notify: { notified += 1 },
                               hasPending: { false }, resume: { XCTFail("empty queue resumed") })
            XCTAssertEqual(notified, 1)
            XCTAssertNotNil(gate.begin(peer: peer))
        }
    }

    func testPeersIndependentAndStopInvalidatesAll() async throws {
        try await MainActor.run {
            let gate = BLESendLoopGate(), a = UUID(), b = UUID()
            let first = try XCTUnwrap(gate.begin(peer: a))
            let second = try XCTUnwrap(gate.begin(peer: b))
            gate.notifyDrained(peer: a, token: first, notify: {
                gate.invalidateAll()
            }, hasPending: { true }, resume: { XCTFail("stopped owner resumed") })
            XCTAssertFalse(gate.owns(peer: a, token: first))
            XCTAssertFalse(gate.owns(peer: b, token: second))
            XCTAssertNotNil(gate.begin(peer: a))
        }
    }
}
