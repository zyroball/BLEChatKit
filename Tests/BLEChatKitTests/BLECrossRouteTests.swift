import Foundation
import CoreBluetooth
import XCTest
@testable import BLEChatKit

final class BLECrossRouteTests: XCTestCase {
    func testManagerSharesCompletedIDsInBothDirections() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID()
            let message = "same logical content"
            for (first, second) in [(central.messageAssembler, peripheral.messageAssembler),
                                    (peripheral.messageAssembler, central.messageAssembler)] {
                let id = UUID()
                var deliveries = 0
                for packet in try BLEMessagePacketBuilder.build(message: message, chunkSize: 3, messageID: id) {
                    XCTAssertFalse(first.isDuplicatePacket(packet, from: peer))
                    if let data = first.append(packet, from: peer) {
                        XCTAssertEqual(data, Data(message.utf8))
                        first.markMessageCompleted(messageID: id, from: peer)
                        deliveries += 1
                    }
                }
                for packet in try BLEMessagePacketBuilder.build(message: message, chunkSize: 5, messageID: id) {
                    XCTAssertTrue(second.isDuplicatePacket(packet, from: peer))
                    if second.append(packet, from: peer) != nil { deliveries += 1 }
                }
                XCTAssertEqual(deliveries, 1)
                XCTAssertEqual(second.pendingMessageCount, 0)
            }
            withExtendedLifetime(manager) {}
        }
    }

    func testPartialBuffersStayIndependentAndOneRouteCleanupPreservesOther() {
        let history = BLECompletedMessageHistory()
        let first = BLEMessageAssembler(completedHistory: history)
        let second = BLEMessageAssembler(completedHistory: history)
        let peer = UUID(), id = UUID()
        let a = BLEMessagePacket(messageID: id, chunkIndex: 0, totalChunks: 2, payload: Data("ab".utf8))
        let b = BLEMessagePacket(messageID: id, chunkIndex: 0, totalChunks: 3, payload: Data("a".utf8))
        let c = BLEMessagePacket(messageID: id, chunkIndex: 1, totalChunks: 3, payload: Data("b".utf8))
        let d = BLEMessagePacket(messageID: id, chunkIndex: 2, totalChunks: 3, payload: Data("c".utf8))
        XCTAssertNil(first.append(a, from: peer))
        XCTAssertNil(second.append(b, from: peer))
        XCTAssertNil(second.append(c, from: peer))
        first.resetPendingMessages(for: peer)
        XCTAssertEqual(first.pendingMessageCount, 0)
        XCTAssertEqual(second.pendingMessageCount, 1)
        XCTAssertEqual(second.append(d, from: peer), Data("abc".utf8))
        second.markMessageCompleted(messageID: id, from: peer)
        second.resetAllPendingMessages()
        XCTAssertTrue(first.isDuplicatePacket(a, from: peer))
        XCTAssertEqual(first.pendingMessageCount, 0)
    }

    func testSharedHistoryDoesNotMergeDistinctPeersAndStandaloneRemainsIndependent() {
        let history = BLECompletedMessageHistory()
        let first = BLEMessageAssembler(completedHistory: history)
        let second = BLEMessageAssembler(completedHistory: history)
        let standalone = BLEMessageAssembler()
        let peer = UUID(), other = UUID(), id = UUID()
        let packet = BLEMessagePacket(messageID: id, chunkIndex: 0, totalChunks: 1, payload: Data("x".utf8))
        first.markMessageCompleted(messageID: id, from: peer)
        XCTAssertTrue(second.isDuplicatePacket(packet, from: peer))
        XCTAssertFalse(second.isDuplicatePacket(packet, from: other))
        XCTAssertEqual(second.append(packet, from: other), Data("x".utf8))
        XCTAssertEqual(standalone.append(packet, from: peer), Data("x".utf8))
    }

    func testSharedHistoryBoundAndRenewalAcrossRoutes() {
        let history = BLECompletedMessageHistory()
        let first = BLEMessageAssembler(completedHistory: history)
        let second = BLEMessageAssembler(completedHistory: history)
        let peer = UUID(), keep = UUID(), oldest = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now = start
        first.nowProvider = { now }
        second.nowProvider = { now }
        first.markMessageCompleted(messageID: keep, from: peer)
        now = start.addingTimeInterval(1)
        second.markMessageCompleted(messageID: oldest, from: peer)
        now = start.addingTimeInterval(2)
        for index in 0..<998 {
            (index % 2 == 0 ? first : second).markMessageCompleted(messageID: UUID(), from: peer)
        }
        now = start.addingTimeInterval(299)
        let packet = BLEMessagePacket(messageID: keep, chunkIndex: 0, totalChunks: 1, payload: Data([1]))
        XCTAssertTrue(second.isDuplicatePacket(packet, from: peer))
        now = start.addingTimeInterval(299.5)
        first.markMessageCompleted(messageID: UUID(), from: peer)
        XCTAssertFalse(first.isMessageCompleted(messageID: oldest, from: peer))
        XCTAssertTrue(first.isMessageCompleted(messageID: keep, from: peer))
        now = start.addingTimeInterval(598)
        XCTAssertTrue(first.isMessageCompleted(messageID: keep, from: peer))
        now = start.addingTimeInterval(599)
        XCTAssertFalse(second.isMessageCompleted(messageID: keep, from: peer))
    }

    func testCentralFailureRetriesThroughActualPeripheralQueueAndACK() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID(), a = UUID(), b = UUID()
            manager.start()
            manager.centralDidBecomeReady(deviceID: peer)
            manager.peripheralDidSubscribe(centralID: peer)
            for id in [a, b] {
                let packets = try BLEMessagePacketBuilder.build(message: "same content", chunkSize: 3, messageID: id)
                try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            }
            var failed: [UUID] = [], completed: [UUID] = []
            let retry: (UUID) throws -> Bool = { id in
                try manager.sendUsingReadyRoute(to: peer, centralSend: {
                    XCTFail("stale route")
                    return false
                }, peripheralSend: {
                    let packets = try BLEMessagePacketBuilder.build(message: "same content", chunkSize: 4, messageID: id)
                    try peripheral.enqueueMessagePackets(packets, callerID: id, to: peer, maximumLength: 128)
                    return true
                })
            }
            manager.onSendCompleted = { id, device in
                XCTAssertEqual(device, peer)
                completed.append(id)
            }
            manager.onSendFailed = { id, _, _ in
                guard let id else { XCTFail("missing ID"); return }
                XCTAssertTrue(manager.isReady(for: peer))
                if failed.isEmpty {
                    do {
                        _ = try retry(id == a ? b : a)
                        XCTFail("ID awaiting its failure callback must be rejected")
                    } catch BLETransportError.invalidMessage {
                        // Expected: the old failure has not been delivered yet.
                    } catch {
                        XCTFail("Unexpected rejection: \(error)")
                    }
                }
                failed.append(id)
                do {
                    let wasAccepted = try retry(id)
                    XCTAssertTrue(wasAccepted)
                } catch {
                    XCTFail("retry: \(error)")
                }
                // No ACK may finish a send before simulated final submission.
                peripheral.handleAcknowledgment(messageID: id, from: peer)
                XCTAssertTrue(completed.isEmpty)
            }
            XCTAssertFalse(central.handleNotificationState(for: peer, isNotifying: false, error: nil))
            XCTAssertEqual(Set(failed), Set([a, b]))
            XCTAssertEqual(failed.count, 2)
            for id in [a, b] {
                // Only the radio's last-chunk submission is simulated.
                central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
                central.handleAcknowledgment(messageID: id, from: peer)
                peripheral.handleAcknowledgment(messageID: id, from: peer)
                peripheral.handleAcknowledgment(messageID: id, from: peer)
            }
            XCTAssertEqual(completed, [a, b])
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            manager.onSendFailed = nil
            manager.onSendCompleted = nil
        }
    }

    func testPeripheralUnsubscribeRetriesThroughActualCentralQueueAndACK() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID(), id = UUID()
            manager.start()
            manager.peripheralDidSubscribe(centralID: peer)
            manager.centralDidBecomeReady(deviceID: peer)
            let packets = try BLEMessagePacketBuilder.build(message: "same content", chunkSize: 3, messageID: id)
            try peripheral.enqueueMessagePackets(packets, callerID: id, to: peer, maximumLength: 128)
            var failed = 0, completed = 0
            manager.onSendCompleted = { mid, device in
                XCTAssertEqual(mid, id)
                XCTAssertEqual(device, peer)
                completed += 1
            }
            manager.onSendFailed = { mid, device, _ in
                XCTAssertEqual(mid, id)
                XCTAssertEqual(device, peer)
                XCTAssertTrue(manager.isReady(for: peer))
                failed += 1
                do {
                    let accepted = try manager.sendUsingReadyRoute(to: peer, centralSend: {
                        try central.enqueueMessagePackets(packets, callerID: id, to: peer)
                        return true
                    }, peripheralSend: {
                        XCTFail("unsubscribed route")
                        return false
                    })
                    XCTAssertTrue(accepted)
                } catch { XCTFail("retry: \(error)") }
            }
            peripheral.handleUnsubscribe(centralID: peer)
            peripheral.handleUnsubscribe(centralID: peer)
            XCTAssertEqual(failed, 1)
            central.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completed, 0)
            central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
            peripheral.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completed, 0)
            central.handleAcknowledgment(messageID: id, from: peer)
            central.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completed, 1)
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            manager.onSendFailed = nil
            manager.onSendCompleted = nil
        }
    }

    func testLateCentralWriteCannotRetryAfterIDIsReservedOnPeripheral() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID(), id = UUID()
            let packets = try BLEMessagePacketBuilder.build(message: "same content", chunkSize: 32, messageID: id)
            let oldWrite = try BLEOutgoingPacketQueue.OutgoingPacket(messageID: id,
                data: packets[0].encode(), isLastChunk: true)
            let control = BLEOutgoingPacketQueue.OutgoingPacket(messageID: id,
                data: BLEAcknowledgmentPacket(messageID: id).encode(), isLastChunk: false, isControl: true)
            manager.start()
            manager.centralDidBecomeReady(deviceID: peer)
            manager.peripheralDidSubscribe(centralID: peer)
            try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            XCTAssertFalse(central.isTerminalMessageWrite(oldWrite, for: peer))
            var completions = 0
            manager.onSendCompleted = { _, _ in completions += 1 }
            central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
            central.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completions, 1)

            // The old Central ATT response can arrive after the caller begins
            // an identical-ID retry through the other ready route.
            try peripheral.enqueueMessagePackets(packets, callerID: id, to: peer, maximumLength: 128)
            XCTAssertNotNil(central.sendLedger.callerID(wire: id, peer: peer))
            XCTAssertTrue(central.isTerminalMessageWrite(oldWrite, for: peer))
            XCTAssertFalse(central.isTerminalMessageWrite(control, for: peer))
            central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
            central.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completions, 1)
            peripheral.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completions, 2)
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
        }
    }

    func testDirectWriteSharesQueueAndReleasesCapacityWithoutLogicalCallbacks() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID(), id = UUID()
            var completed: [UUID] = []
            var failed: [UUID] = []
            manager.onSendCompleted = { messageID, _ in completed.append(messageID) }
            manager.onSendFailed = { messageID, _, _ in
                if let messageID { failed.append(messageID) }
            }

            let raw = try BLETransport.encode("direct message")
            try central.enqueueDirectWrite(raw, to: peer)
            let packets = try BLEMessagePacketBuilder.build(message: "chunked", chunkSize: 2, messageID: id)
            try central.enqueueMessagePackets(packets, callerID: id, to: peer)
            try central.enqueueDirectWrite(raw, to: peer)
            let reserved = central.sendLedger.reservedBytes
            XCTAssertTrue(central.completeDirectWrite(for: peer, error: nil))
            XCTAssertEqual(central.sendLedger.reservedBytes, reserved - raw.count)
            XCTAssertFalse(central.completeDirectWrite(for: peer, error: nil))
            XCTAssertTrue(completed.isEmpty)

            central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
            central.handleAcknowledgment(messageID: id, from: peer)
            XCTAssertEqual(completed, [id])
            XCTAssertEqual(central.sendLedger.reservedBytes, raw.count)
            XCTAssertTrue(central.completeDirectWrite(for: peer, error: BLETransportError.invalidMessage))
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            XCTAssertTrue(failed.isEmpty)

            try central.enqueueDirectWrite(raw, to: peer)
            XCTAssertFalse(central.handleNotificationState(for: peer, isNotifying: false, error: nil))
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            XCTAssertTrue(failed.isEmpty)
        }
    }

    func testOldServiceCallbacksCannotReplaceCurrentCharacteristicDiscovery() {
        var discovery = BLEServiceDiscoveryState()
        let peer = UUID(), other = UUID()
        let old = CBMutableService(type: BLEUUID.service, primary: true)
        let current = CBMutableService(type: BLEUUID.service, primary: true)
        discovery.begin(old, for: peer)
        discovery.begin(old, for: other)
        discovery.clear(for: peer)
        discovery.begin(current, for: peer)

        XCTAssertFalse(discovery.acceptDiscovery(old, for: peer))
        XCTAssertFalse(discovery.isCurrentInvalidation([old], for: peer, discoveringServices: false))
        XCTAssertTrue(discovery.acceptDiscovery(current, for: peer))
        XCTAssertFalse(discovery.acceptDiscovery(current, for: peer))
        XCTAssertTrue(discovery.isCurrentInvalidation([current], for: peer, discoveringServices: false))
        XCTAssertTrue(discovery.acceptDiscovery(old, for: other))
        discovery.clear(for: peer)
        XCTAssertFalse(discovery.acceptDiscovery(current, for: peer))
        XCTAssertFalse(discovery.isCurrentInvalidation([current], for: peer, discoveringServices: false))
        XCTAssertTrue(discovery.isCurrentInvalidation([current], for: peer, discoveringServices: true))
    }

    func testDiscoveryCacheBoundsIdlePeersAndRetainsActivePeers() {
        var cache = BLEDiscoveryCache<String>(idleLimit: 2, idleLifetime: 300)
        let active = UUID(), oldest = UUID(), refreshed = UUID(), newest = UUID()
        cache.record("active", for: active, now: 0)
        cache.record("oldest", for: oldest, now: 1)
        cache.record("refreshed", for: refreshed, now: 2)
        cache.record("refreshed again", for: refreshed, now: 250)
        cache.record("newest", for: newest, now: 250)
        XCTAssertEqual(cache.prune(now: 250, protected: [active]), [oldest])
        XCTAssertEqual(cache[active], "active")
        XCTAssertEqual(cache[refreshed], "refreshed again")
        XCTAssertEqual(cache[newest], "newest")
        XCTAssertTrue(cache.prune(now: 549, protected: [active]).isEmpty)
        XCTAssertEqual(Set(cache.prune(now: 550, protected: [active])), [refreshed, newest])
        XCTAssertEqual(cache[active], "active")
        XCTAssertEqual(cache.prune(now: 550, protected: []), [active])

        cache.record("rediscovered", for: oldest, now: 551)
        XCTAssertEqual(cache[oldest], "rediscovered")
        cache.removeAll()
        XCTAssertTrue(cache.keys.isEmpty)
    }

    func testDuplicateReplayAcknowledgesOnlyFinalChunkAcrossRoutes() throws {
        let history = BLECompletedMessageHistory()
        let initial = BLEMessageAssembler(completedHistory: history)
        let alternate = BLEMessageAssembler(completedHistory: history)
        let peer = UUID(), id = UUID()
        let packets = try BLEMessagePacketBuilder.build(message: String(repeating: "A", count: 200_000),
                                                        chunkSize: 488, messageID: id)
        XCTAssertGreaterThan(packets.count, 400)
        var delivered = 0
        for packet in packets {
            XCTAssertNil(initial.duplicateDisposition(packet, from: peer))
            if initial.append(packet, from: peer) != nil {
                initial.markMessageCompleted(messageID: id, from: peer)
                delivered += 1
            }
        }
        XCTAssertEqual(delivered, 1)
        for assembler in [alternate, initial] {
            // Each complete replay needs one response, including when the first
            // re-ACK was itself lost. Partial prefixes must never enqueue ACKs.
            for _ in 0..<2 {
                let dispositions = packets.map { assembler.duplicateDisposition($0, from: peer) }
                XCTAssertTrue(dispositions.dropLast().allSatisfy { $0 == .discard })
                XCTAssertEqual(dispositions.last!, .acknowledge)
                XCTAssertEqual(dispositions.filter { $0 == .acknowledge }.count, 1)
                XCTAssertEqual(assembler.pendingMessageCount, 0)
            }
        }
        let singleID = UUID()
        initial.markMessageCompleted(messageID: singleID, from: peer)
        let single = BLEMessagePacket(messageID: singleID, chunkIndex: 0, totalChunks: 1, payload: Data([1]))
        XCTAssertEqual(alternate.duplicateDisposition(single, from: peer), .acknowledge)
        XCTAssertNil(alternate.duplicateDisposition(single, from: UUID()))
    }

}
