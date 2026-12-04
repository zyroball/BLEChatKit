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
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), wire: UUID(), peer: other, bytes: 1))
            XCTAssertEqual(ledger.reservedBytes, 15)
            XCTAssertEqual(ledger.finish(wire: first, peer: peer), first)
            XCTAssertNil(ledger.finish(wire: first, peer: peer))
            XCTAssertEqual(ledger.reservedBytes, 5)
        }
    }

    func testDuplicateAndRetention() async throws {
        try await MainActor.run {
            var now: TimeInterval = 0
            let ledger = BLESendLedger(retention: 300, now: { now })
            let peer = UUID(), other = UUID(), id = UUID(), wire = UUID()
            try ledger.reserve(message: id, wire: wire, peer: peer, bytes: 5)
            XCTAssertThrowsError(try ledger.reserve(message: id, wire: UUID(), peer: peer, bytes: 9))
            try ledger.reserve(message: id, wire: UUID(), peer: other, bytes: 9)
            XCTAssertEqual(ledger.finish(wire: wire, peer: peer), id)
            now = 299
            XCTAssertThrowsError(try ledger.reserve(message: id, wire: UUID(), peer: peer, bytes: 5))
            now = 300
            try ledger.reserve(message: id, wire: UUID(), peer: peer, bytes: 5)
        }
    }

    func testHistoryDoesNotBlockNewSends() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(now: { 0 })
            let peer = UUID()
            for _ in 0..<1_001 {
                let id = UUID(), wire = UUID()
                try ledger.reserve(message: id, wire: wire, peer: peer, bytes: 1)
                XCTAssertEqual(ledger.finish(wire: wire, peer: peer), id)
            }
            XCTAssertEqual(ledger.reservedBytes, 0)
            try ledger.reserve(message: UUID(), wire: UUID(), peer: UUID(), bytes: 1)
        }
    }

    func testLateAndEarlyACKCannotCompleteReusedCallerID() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(recentLimit: 0)
            let peer = UUID(), caller = UUID(), oldWire = UUID(), newWire = UUID()
            try ledger.reserve(message: caller, wire: oldWire, peer: peer, bytes: 1)
            XCTAssertFalse(ledger.canAcceptACK(wire: oldWire, peer: peer))
            ledger.markFinalSubmitted(wire: oldWire, peer: peer)
            XCTAssertTrue(ledger.canAcceptACK(wire: oldWire, peer: peer))
            XCTAssertEqual(ledger.finish(wire: oldWire, peer: peer), caller)
            try ledger.reserve(message: caller, wire: newWire, peer: peer, bytes: 1)
            XCTAssertFalse(ledger.canAcceptACK(wire: oldWire, peer: peer))
            XCTAssertNil(ledger.finish(wire: oldWire, peer: peer))
            XCTAssertFalse(ledger.canAcceptACK(wire: newWire, peer: peer))
            ledger.markFinalSubmitted(wire: newWire, peer: peer)
            XCTAssertTrue(ledger.canAcceptACK(wire: newWire, peer: peer))
            XCTAssertEqual(ledger.finish(wire: newWire, peer: peer), caller)
            XCTAssertNil(ledger.finish(wire: newWire, peer: peer))
        }
    }

    func testActiveCountLimits() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(peerCount: 1, totalCount: 2)
            let peer = UUID(), other = UUID(), id = UUID(), wire = UUID()
            try ledger.reserve(message: id, wire: wire, peer: peer, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), wire: UUID(), peer: peer, bytes: 1))
            try ledger.reserve(message: UUID(), wire: UUID(), peer: other, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), wire: UUID(), peer: UUID(), bytes: 1))
            XCTAssertEqual(ledger.finish(wire: wire, peer: peer), id)
            try ledger.reserve(message: UUID(), wire: UUID(), peer: peer, bytes: 1)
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
}
