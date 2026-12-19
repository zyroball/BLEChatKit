import XCTest
@testable import BLEChatKit

final class BLESendLedgerTests: XCTestCase {
    func testCapacityAndRelease() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(peerBytes: 10, totalBytes: 15, peerCount: 2, totalCount: 3)
            let peer = UUID(), other = UUID(), first = UUID(), second = UUID()
            try ledger.reserve(message: first, wire: first, peer: peer, bytes: 10)
            XCTAssertThrowsError(try ledger.reserve(message: second, wire: second, peer: peer, bytes: 1))
            try ledger.reserve(message: second, wire: second, peer: other, bytes: 5)
            XCTAssertThrowsError(try ledger.reserve(message: first, wire: first, peer: other, bytes: 1))
            XCTAssertEqual(ledger.reservedBytes, 15)
            XCTAssertEqual(ledger.finish(wire: first, peer: peer), first)
            XCTAssertNil(ledger.finish(wire: first, peer: peer))
            XCTAssertEqual(ledger.reservedBytes, 5)
        }
    }

    func testDuplicateAndImmediateRetryWithSameWireID() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let peer = UUID(), id = UUID()
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 5)
            XCTAssertThrowsError(try ledger.reserve(message: id, wire: id, peer: peer, bytes: 5))
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 5)
            XCTAssertEqual(ledger.callerID(wire: id, peer: peer), id)
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
        }
    }

    func testHistoryDoesNotBlockNewSends() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let peer = UUID()
            for _ in 0..<2_001 {
                let id = UUID()
                try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
                XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            }
            XCTAssertEqual(ledger.reservedBytes, 0)
            let next = UUID()
            try ledger.reserve(message: next, wire: next, peer: UUID(), bytes: 1)
        }
    }

    func testRetryGenerationAndACKGate() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let peer = UUID(), other = UUID(), id = UUID()
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
            let old = ledger.generation(wire: id, peer: peer)
            XCTAssertNotNil(old)
            XCTAssertFalse(ledger.canAcceptACK(wire: id, peer: peer))
            ledger.markFinalSubmitted(wire: id, peer: peer)
            XCTAssertTrue(ledger.canAcceptACK(wire: id, peer: peer))
            XCTAssertFalse(ledger.canAcceptACK(wire: id, peer: other))
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
            XCTAssertNotEqual(ledger.generation(wire: id, peer: peer), old)
            XCTAssertFalse(ledger.canAcceptACK(wire: id, peer: peer))
            ledger.markFinalSubmitted(wire: id, peer: peer)
            XCTAssertTrue(ledger.canAcceptACK(wire: id, peer: peer))
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            XCTAssertNil(ledger.finish(wire: id, peer: peer))
        }
    }

    func testActiveCountLimits() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(peerCount: 1, totalCount: 2)
            let peer = UUID(), other = UUID(), id = UUID(), second = UUID(), third = UUID()
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: second, wire: second, peer: peer, bytes: 1))
            try ledger.reserve(message: id, wire: id, peer: other, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: third, wire: third, peer: UUID(), bytes: 1))
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            try ledger.reserve(message: second, wire: second, peer: peer, bytes: 1)
        }
    }

    func testRejectMismatchedWireID() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), wire: UUID(), peer: UUID(), bytes: 1))
            XCTAssertEqual(ledger.reservedBytes, 0)
        }
    }

    func testControlPacketsAreNotLogicalMessages() {
        let queue = BLEOutgoingPacketQueue()
        let peer = UUID(), id = UUID()
        let control = BLEOutgoingPacketQueue.OutgoingPacket(messageID: id, data: Data([1]), isLastChunk: false, isControl: true)
        let message = BLEOutgoingPacketQueue.OutgoingPacket(messageID: id, data: Data([2]), isLastChunk: true)
        queue.enqueue([control], for: peer)
        XCTAssertFalse(queue.contains(messageID: id, for: peer))
        XCTAssertTrue(queue.messageIDs(for: peer).isEmpty)
        XCTAssertFalse(queue.canEnqueueControl(messageID: id, for: peer))
        queue.enqueue([message], for: peer)
        queue.removePackets(messageID: id, for: peer)
        XCTAssertEqual(queue.count(for: peer), 1)
        XCTAssertTrue(queue.peek(for: peer)?.isControl == true)
    }

    func testTerminalInFlightPacketMustDrainBeforeIDReuse() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(), queue = BLEOutgoingPacketQueue()
            let peer = UUID(), id = UUID()
            let packet = BLEOutgoingPacketQueue.OutgoingPacket(messageID: id, data: Data([1]), isLastChunk: true)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
            queue.enqueue([packet], for: peer)
            ledger.markFinalSubmitted(wire: id, peer: peer)
            queue.removePackets(messageID: id, for: peer, preservingFirstPacket: true)
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            XCTAssertTrue(queue.contains(messageID: id, for: peer))
            XCTAssertNotNil(queue.dequeue(for: peer))
            XCTAssertFalse(queue.contains(messageID: id, for: peer))
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
        }
    }

    // Simulates a legacy receiver: first ACK is lost, caller retries with the
    // same ID, receiver suppresses delivery and returns an ACK for that ID.
    func testLegacyReceiverDeduplicatesApplicationRetryAfterLostACK() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let assembler = BLEMessageAssembler()
            let peer = UUID(), id = UUID()
            let message = "HELLO WORLD"
            let first = try BLEMessagePacketBuilder.build(message: message, chunkSize: 5, messageID: id)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 100)
            var deliveries = 0
            for packet in first {
                let decoded = try BLEMessagePacket.decode(from: packet.encode())
                XCTAssertEqual(decoded.messageID, id)
                if let data = assembler.append(decoded, from: peer) {
                    XCTAssertEqual(data, Data(message.utf8))
                    assembler.markMessageCompleted(messageID: id, from: peer)
                    deliveries += 1
                }
            }
            ledger.markFinalSubmitted(wire: id, peer: peer)
            // ACK lost: the sender eventually reports failure and releases its reservation.
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
            assembler.resetPendingMessages(for: peer)
            let retry = try BLEMessagePacketBuilder.build(message: message, chunkSize: 4, messageID: id)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 100)
            XCTAssertFalse(ledger.canAcceptACK(wire: id, peer: peer))
            for packet in retry {
                let decoded = try BLEMessagePacket.decode(from: packet.encode())
                XCTAssertEqual(decoded.messageID, id)
                XCTAssertTrue(assembler.isMessageCompleted(messageID: decoded.messageID, from: peer))
                if assembler.append(decoded, from: peer) != nil { deliveries += 1 }
            }
            ledger.markFinalSubmitted(wire: id, peer: peer)
            let ack = try BLEAcknowledgmentPacket.decode(from: BLEAcknowledgmentPacket(messageID: id).encode())
            XCTAssertTrue(ledger.canAcceptACK(wire: ack.messageID, peer: peer))
            XCTAssertEqual(ledger.finish(wire: ack.messageID, peer: peer), id)
            XCTAssertNil(ledger.finish(wire: ack.messageID, peer: peer))
            XCTAssertEqual(deliveries, 1)
            XCTAssertEqual(ledger.reservedBytes, 0)
        }
    }

    // Exercises the production failure-delivery helper; Ready is a simulated
    // route state. Actual CoreBluetooth callbacks require Apple integration tests.
    func testFailurePublishesNotReadyBeforeCallbackAndAllowsRetry() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(peerBytes: 10, totalBytes: 10)
            let peer = UUID(), id = UUID()
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 10)
            ledger.markFinalSubmitted(wire: id, peer: peer)
            let failure = try XCTUnwrap(ledger.prepareFailure(wire: id, peer: peer))
            XCTAssertEqual(ledger.reservedBytes, 0)
            XCTAssertFalse(ledger.canAcceptACK(wire: id, peer: peer))
            var ready = true
            var events: [String] = []
            ledger.deliverFailures([failure], afterStateUpdate: {
                ready = false
                events.append("notReady")
                do {
                    try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
                    XCTFail("Reused ID before failure notification")
                } catch {}
            }) { ticket in
                XCTAssertFalse(ready)
                XCTAssertEqual(ticket.messageID, id)
                events.append("failed")
                do {
                    try ledger.reserve(message: id, wire: id, peer: peer, bytes: 10)
                } catch { XCTFail("Retry from failure callback: \(error)") }
            }
            XCTAssertEqual(events, ["notReady", "failed"])
            XCTAssertEqual(ledger.reservedBytes, 10)
            XCTAssertEqual(ledger.finish(wire: id, peer: peer), id)
        }
    }

    func testBatchFailureProtectsLaterIDsAndOtherPeersRemainIndependent() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let peer = UUID(), other = UUID(), first = UUID(), second = UUID()
            try ledger.reserve(message: first, wire: first, peer: peer, bytes: 3)
            try ledger.reserve(message: second, wire: second, peer: peer, bytes: 4)
            let a = try XCTUnwrap(ledger.prepareFailure(wire: first, peer: peer))
            let b = try XCTUnwrap(ledger.prepareFailure(wire: second, peer: peer))
            XCTAssertEqual(ledger.reservedBytes, 0)
            try ledger.reserve(message: second, wire: second, peer: other, bytes: 2)
            var seen: [UUID] = []
            ledger.deliverFailures([a, b]) { ticket in
                seen.append(ticket.messageID)
                if ticket.messageID == first {
                    do {
                        try ledger.reserve(message: second, wire: second, peer: peer, bytes: 1)
                        XCTFail("Later failure ID was reused")
                    } catch {}
                    do {
                        try ledger.reserve(message: first, wire: first, peer: peer, bytes: 1)
                    } catch { XCTFail("Current failure should permit retry: \(error)") }
                }
            }
            XCTAssertEqual(seen, [first, second])
            XCTAssertEqual(ledger.reservedBytes, 3)
            try ledger.reserve(message: second, wire: second, peer: peer, bytes: 1)
            XCTAssertEqual(ledger.reservedBytes, 4)
        }
    }

    func testStaleFailureTicketCannotReleaseNewGenerationProtection() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger()
            let peer = UUID(), id = UUID()
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
            let old = try XCTUnwrap(ledger.prepareFailure(wire: id, peer: peer))
            XCTAssertNil(ledger.prepareFailure(wire: id, peer: peer))
            ledger.deliverFailures([old]) { _ in }
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 2)
            let next = try XCTUnwrap(ledger.prepareFailure(wire: id, peer: peer))
            ledger.deliverFailures([old]) { _ in XCTFail("Stale ticket delivered") }
            XCTAssertThrowsError(try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1))
            var count = 0
            ledger.deliverFailures([next, next]) { _ in count += 1 }
            XCTAssertEqual(count, 1)
            try ledger.reserve(message: id, wire: id, peer: peer, bytes: 1)
        }
    }

    func testEmptyFailureBatchStillPublishesState() async {
        await MainActor.run {
            let ledger = BLESendLedger()
            var updated = false
            ledger.deliverFailures([], afterStateUpdate: { updated = true }) { _ in
                XCTFail("Unexpected failure")
            }
            XCTAssertTrue(updated)
        }
    }
}
