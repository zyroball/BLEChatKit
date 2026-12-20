import Foundation
import XCTest
@testable import BLEChatKit

final class BLEResidualIntegrationTests: XCTestCase {
    @MainActor
    private final class Events: BLEChatManagerDelegate {
        var events: [String] = []
        var discoveries: [BLEDevice] = []
        func chatManagerDidUpdateBluetoothState(_ state: BLECentralState) {}
        func chatManagerDidDiscover(_ device: BLEDevice) { discoveries.append(device) }
        func chatManagerDidChangeConnectionState(deviceID: UUID, state: BLEConnectionState) {}
        func chatManagerDidBecomeReady(deviceID: UUID) { events.append("ready") }
        func chatManagerDidBecomeNotReady(deviceID: UUID) { events.append("notReady") }
        func chatManagerDidReceiveMessage(_ message: String, from deviceID: UUID) {}
        func chatManagerDidFail(_ error: Error) {}
    }

    // Real manager, Central queue, failure handling and shared ledger;
    // the radio and alternate physical write are deliberately not exercised.
    func testNotificationErrorPublishesNotReadyBeforeFailures() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let events = Events()
            manager.delegate = events
            let peer = UUID(), id = UUID()
            manager.start()
            manager.centralDidBecomeReady(deviceID: peer)
            let packets = try BLEMessagePacketBuilder.build(message: "hello", chunkSize: 2, messageID: id)
            try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            let error = NSError(domain: "test.notification", code: 42)
            var failures: [UUID] = []
            manager.onSendFailed = { mid, device, received in
                XCTAssertEqual(device, peer)
                XCTAssertEqual((received as NSError).domain, error.domain)
                XCTAssertEqual((received as NSError).code, error.code)
                XCTAssertFalse(manager.isReady(for: peer))
                XCTAssertEqual(central.sendLedger.reservedBytes, 0)
                events.events.append("failed")
                if let mid { failures.append(mid) }
                XCTAssertFalse(manager.sendUsingReadyRoute(to: peer, centralSend: {
                    XCTFail("stale Central route")
                    return true
                }, peripheralSend: {
                    XCTFail("unexpected Peripheral route")
                    return true
                }))
            }
            // Error wins even if the characteristic still reports notifying.
            XCTAssertFalse(central.handleNotificationState(for: peer, isNotifying: true, error: error))
            XCTAssertEqual(events.events, ["ready", "notReady", "failed"])
            XCTAssertEqual(failures, [id])
            XCTAssertFalse(central.handleNotificationState(for: peer, isNotifying: false, error: error))
            XCTAssertEqual(failures, [id])
            manager.onSendFailed = nil
        }
    }

    func testAlternateReadyRouteProtectsLaterFailureIDDuringReentry() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let events = Events()
            manager.delegate = events
            let peer = UUID(), a = UUID(), b = UUID()
            manager.start()
            manager.centralDidBecomeReady(deviceID: peer)
            manager.peripheralDidSubscribe(centralID: peer)
            XCTAssertTrue(central.sendLedger === peripheral.sendLedger)
            for id in [a, b] {
                let packets = try BLEMessagePacketBuilder.build(message: "hello", chunkSize: 2, messageID: id)
                try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            }
            var delivered: [UUID] = []
            var accepted: [UUID] = []
            let retry: (UUID) throws -> Bool = { id in
                try manager.sendUsingReadyRoute(to: peer, centralSend: {
                    XCTFail("removed Central route selected")
                    return false
                }, peripheralSend: {
                    // Simulate the physical transport boundary, retaining actual
                    // shared-ledger admission and the same logical message ID.
                    try peripheral.sendLedger.reserve(message: id, wire: id, peer: peer, bytes: 5)
                    accepted.append(id)
                    return true
                })
            }
            manager.onSendFailed = { mid, device, error in
                guard let mid else { XCTFail("missing message ID"); return }
                XCTAssertEqual(device, peer)
                XCTAssertEqual((error as NSError).code, 1012)
                XCTAssertTrue(manager.isReady(for: peer))
                if delivered.isEmpty {
                    let later = mid == a ? b : a
                    do {
                        _ = try retry(later)
                        XCTFail("ID awaiting its failure callback must be rejected")
                    } catch BLETransportError.invalidMessage {
                        // Expected: the old failure has not been delivered yet.
                    } catch {
                        XCTFail("Unexpected rejection: \(error)")
                    }
                }
                delivered.append(mid)
                do {
                    let wasAccepted = try retry(mid)
                    XCTAssertTrue(wasAccepted)
                } catch { XCTFail("same-ID retry rejected: \(error)") }
            }
            XCTAssertFalse(central.handleNotificationState(for: peer, isNotifying: false, error: nil))
            XCTAssertEqual(Set(delivered), Set([a, b]))
            XCTAssertEqual(delivered.count, 2)
            XCTAssertEqual(accepted, delivered)
            XCTAssertEqual(events.events, ["ready"])
            XCTAssertEqual(peripheral.sendLedger.reservedBytes, 10)
            XCTAssertEqual(peripheral.sendLedger.finish(wire: a, peer: peer), a)
            XCTAssertEqual(peripheral.sendLedger.finish(wire: b, peer: peer), b)
            XCTAssertEqual(peripheral.sendLedger.reservedBytes, 0)
            manager.onSendFailed = nil
        }
    }

    func testSuccessfulNotificationDoesNotDetachPending() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID(), id = UUID()
            manager.start()
            manager.centralDidBecomeReady(deviceID: peer)
            let packets = try BLEMessagePacketBuilder.build(message: "hello", chunkSize: 2, messageID: id)
            try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            manager.onSendFailed = { _, _, _ in XCTFail("unexpected failure") }
            XCTAssertTrue(central.handleNotificationState(for: peer, isNotifying: true, error: nil))
            XCTAssertTrue(manager.isReady(for: peer))
            XCTAssertNotNil(central.sendLedger.generation(wire: id, peer: peer))
            manager.onSendFailed = nil
            _ = central.handleNotificationState(for: peer, isNotifying: false, error: nil)
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
        }
    }

    // The 300s expiry used to occur between the first and last retry chunks.
    func testDuplicateRetryAcrossOriginalExpiryDoesNotCreatePartialBuffer() {
        let assembler = BLEMessageAssembler()
        let peer = UUID(), id = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now = start
        assembler.nowProvider = { now }
        assembler.markMessageCompleted(messageID: id, from: peer)
        let first = BLEMessagePacket(messageID: id, chunkIndex: 0, totalChunks: 2, payload: Data("a".utf8))
        let last = BLEMessagePacket(messageID: id, chunkIndex: 1, totalChunks: 2, payload: Data("b".utf8))
        now = start.addingTimeInterval(299)
        XCTAssertTrue(assembler.isDuplicatePacket(first, from: peer))
        now = start.addingTimeInterval(310)
        XCTAssertTrue(assembler.isDuplicatePacket(last, from: peer))
        XCTAssertEqual(assembler.pendingMessageCount, 0)
        XCTAssertEqual(assembler.bufferedByteCount, 0)
        now = start.addingTimeInterval(609)
        XCTAssertTrue(assembler.isMessageCompleted(messageID: id, from: peer))
        now = start.addingTimeInterval(610)
        XCTAssertFalse(assembler.isMessageCompleted(messageID: id, from: peer))
    }

    func testDuplicateRenewalIsPeerScopedAndRejectsInvalidChunk() {
        let assembler = BLEMessageAssembler()
        let peer = UUID(), other = UUID(), id = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now = start
        assembler.nowProvider = { now }
        assembler.markMessageCompleted(messageID: id, from: peer)
        assembler.markMessageCompleted(messageID: id, from: other)
        let valid = BLEMessagePacket(messageID: id, chunkIndex: 0, totalChunks: 1, payload: Data([1]))
        let invalid = BLEMessagePacket(messageID: id, chunkIndex: 1, totalChunks: 1, payload: Data([1]))
        now = start.addingTimeInterval(299)
        XCTAssertTrue(assembler.isDuplicatePacket(valid, from: peer))
        XCTAssertFalse(assembler.isDuplicatePacket(invalid, from: other))
        now = start.addingTimeInterval(300)
        XCTAssertTrue(assembler.isMessageCompleted(messageID: id, from: peer))
        XCTAssertFalse(assembler.isMessageCompleted(messageID: id, from: other))
    }

    func testDuplicateRenewalRetainsCompletedHistoryCountBound() {
        let assembler = BLEMessageAssembler()
        let peer = UUID(), keep = UUID(), oldest = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now = start
        assembler.nowProvider = { now }
        assembler.markMessageCompleted(messageID: keep, from: peer)
        now = start.addingTimeInterval(1)
        assembler.markMessageCompleted(messageID: oldest, from: peer)
        now = start.addingTimeInterval(2)
        for _ in 0..<998 { assembler.markMessageCompleted(messageID: UUID(), from: peer) }
        let packet = BLEMessagePacket(messageID: keep, chunkIndex: 0, totalChunks: 1, payload: Data([1]))
        now = start.addingTimeInterval(3)
        XCTAssertTrue(assembler.isDuplicatePacket(packet, from: peer))
        now = start.addingTimeInterval(4)
        assembler.markMessageCompleted(messageID: UUID(), from: peer)
        XCTAssertTrue(assembler.isMessageCompleted(messageID: keep, from: peer))
        XCTAssertFalse(assembler.isMessageCompleted(messageID: oldest, from: peer))
    }
    func testDiscoveryDelegateRetainsNameRSSIAndRepeatedObservations() async {
        await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let events = Events()
            manager.delegate = events
            let peer = UUID(), another = UUID()
            let first = BLEDevice(id: peer, name: "Peer", rssi: -65)
            let observations = [first, first,
                                BLEDevice(id: peer, name: "Peer", rssi: -48),
                                BLEDevice(id: peer, name: "Renamed", rssi: -48),
                                BLEDevice(id: another, name: nil, rssi: -80)]
            for device in observations { manager.centralDidDiscover(device) }
            XCTAssertEqual(events.discoveries, observations)
            XCTAssertTrue(manager.readyDeviceIDs.isEmpty)
        }
    }

}
