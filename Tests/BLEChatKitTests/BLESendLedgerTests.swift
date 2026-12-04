import XCTest
@testable import BLEChatKit

final class BLESendLedgerTests: XCTestCase {
    func testCapacityAndRelease() async throws {
        try await MainActor.run {
            let ledger = BLESendLedger(peerBytes: 10, totalBytes: 15, peerCount: 2, totalCount: 3)
            let peer = UUID(), other = UUID(), first = UUID(), second = UUID()
            try ledger.reserve(message: first, peer: peer, bytes: 10)
            XCTAssertThrowsError(try ledger.reserve(message: second, peer: peer, bytes: 1))
            try ledger.reserve(message: second, peer: other, bytes: 5)
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), peer: other, bytes: 1))
            XCTAssertEqual(ledger.reservedBytes, 15)
            XCTAssertTrue(ledger.finish(message: first, peer: peer))
            XCTAssertFalse(ledger.finish(message: first, peer: peer))
            XCTAssertEqual(ledger.reservedBytes, 5)
            try ledger.reserve(message: UUID(), peer: peer, bytes: 10)
        }
    }

    func testDuplicateAndRetention() async throws {
        try await MainActor.run {
            var now: TimeInterval = 0
            let ledger = BLESendLedger(retention: 300, now: { now })
            let peer = UUID(), other = UUID(), id = UUID()
            try ledger.reserve(message: id, peer: peer, bytes: 5)
            XCTAssertThrowsError(try ledger.reserve(message: id, peer: peer, bytes: 9))
            try ledger.reserve(message: id, peer: other, bytes: 9)
            XCTAssertEqual(ledger.reservedBytes, 14)
            XCTAssertTrue(ledger.finish(message: id, peer: peer))
            now = 299
            XCTAssertThrowsError(try ledger.reserve(message: id, peer: peer, bytes: 5))
            now = 300
            try ledger.reserve(message: id, peer: peer, bytes: 5)
            XCTAssertEqual(ledger.reservedBytes, 14)
        }
    }

    func testCountAndTerminalCapacity() async throws {
        try await MainActor.run {
            var now: TimeInterval = 0
            let ledger = BLESendLedger(peerCount: 1, totalCount: 2, retention: 10, recentLimit: 2, now: { now })
            let peer = UUID(), other = UUID(), id = UUID(), second = UUID()
            try ledger.reserve(message: id, peer: peer, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), peer: peer, bytes: 1))
            try ledger.reserve(message: second, peer: other, bytes: 1)
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), peer: UUID(), bytes: 1))
            XCTAssertTrue(ledger.finish(message: id, peer: peer))
            XCTAssertTrue(ledger.finish(message: second, peer: other))
            XCTAssertThrowsError(try ledger.reserve(message: UUID(), peer: peer, bytes: 1))
            now = 10
            try ledger.reserve(message: UUID(), peer: peer, bytes: 1)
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
