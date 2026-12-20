import XCTest
@testable import BLEChatKit

final class BLEAcknowledgmentContractTests: XCTestCase {
    func testExistingTimeoutAndRetryContract() {
        XCTAssertEqual(BLEAcknowledgmentPolicy.centralWait, 30)
        XCTAssertEqual(BLEAcknowledgmentPolicy.peripheralWait, 15)
        XCTAssertEqual(BLEAcknowledgmentPolicy.retryLimit, 3)
    }

    func testControlOnlyTeardownAndAdmissionErrorsAreSilent() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            let peer = UUID()
            manager.start()
            manager.onSendFailed = { _, _, _ in XCTFail("Internal ACK reported as a user failure") }
            manager.onSendCompleted = { _, _ in XCTFail("Internal ACK reported as a user send") }
            XCTAssertThrowsError(try peripheral.enqueueAcknowledgment(messageID: UUID(), to: peer,
                                                                      maximumLength: 17))
            for _ in 0..<128 {
                let id = UUID()
                XCTAssertTrue(central.enqueueAcknowledgment(messageID: id, to: peer))
                XCTAssertTrue(try peripheral.enqueueAcknowledgment(messageID: id, to: peer, maximumLength: 18))
            }
            XCTAssertFalse(central.enqueueAcknowledgment(messageID: UUID(), to: peer))
            XCTAssertThrowsError(try peripheral.enqueueAcknowledgment(messageID: UUID(), to: peer, maximumLength: 18))
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            _ = central.handleNotificationState(for: peer, isNotifying: false, error: BLESendError.disconnected)
            peripheral.handleUnsubscribe(centralID: peer)
            withExtendedLifetime(manager) {}
        }
    }

    func testControlTeardownCannotFailSameIDOnOtherRoute() async throws {
        try await MainActor.run {
            for viaCentral in [true, false] {
                let central = BLECentral(offlineForTesting: true)
                let peripheral = BLEPeripheral(offlineForTesting: true)
                let manager = BLEChatManager(central: central, peripheral: peripheral)
                manager.start()
                let peer = UUID(), id = UUID()
                let packets = try BLEMessagePacketBuilder.build(message: "payload", chunkSize: 3, messageID: id)
                var completed = [UUID]()
                manager.onSendFailed = { _, _, _ in XCTFail("ACK cleanup detached another route's send") }
                manager.onSendCompleted = { id, _ in completed.append(id) }
                XCTAssertTrue(central.enqueueAcknowledgment(messageID: id, to: peer))
                XCTAssertTrue(try peripheral.enqueueAcknowledgment(messageID: id, to: peer, maximumLength: 18))
                if viaCentral {
                    try central.enqueueMessagePackets(packets, callerID: id, to: peer)
                    peripheral.handleUnsubscribe(centralID: peer)
                } else {
                    try peripheral.enqueueMessagePackets(packets, callerID: id, to: peer, maximumLength: 128)
                    _ = central.handleNotificationState(for: peer, isNotifying: false, error: nil)
                }
                XCTAssertGreaterThan(central.sendLedger.reservedBytes, 0)
                central.sendLedger.markFinalSubmitted(wire: id, peer: peer)
                central.handleAcknowledgment(messageID: id, from: peer)
                peripheral.handleAcknowledgment(messageID: id, from: peer)
                peripheral.handleUnsubscribe(centralID: peer)
                _ = central.handleNotificationState(for: peer, isNotifying: false, error: nil)
                XCTAssertEqual(completed, [id])
                XCTAssertEqual(central.sendLedger.reservedBytes, 0)
                withExtendedLifetime(manager) {}
            }
        }
    }

    func testMixedTeardownFailsOnlyAcceptedMessagesOnce() async throws {
        try await MainActor.run {
            let central = BLECentral(offlineForTesting: true)
            let peripheral = BLEPeripheral(offlineForTesting: true)
            let manager = BLEChatManager(central: central, peripheral: peripheral)
            manager.start()
            let peer = UUID(), a = UUID(), b = UUID()
            var failures = [UUID?]()
            manager.onSendFailed = { id, _, _ in failures.append(id) }
            for id in [a, b, UUID()] {
                XCTAssertTrue(central.enqueueAcknowledgment(messageID: id, to: peer))
                XCTAssertTrue(try peripheral.enqueueAcknowledgment(messageID: id, to: peer, maximumLength: 18))
            }
            try central.enqueueMessagePackets(BLEMessagePacketBuilder.build(message: "a", chunkSize: 1,
                messageID: a), callerID: a, to: peer)
            try peripheral.enqueueMessagePackets(BLEMessagePacketBuilder.build(message: "b", chunkSize: 1,
                messageID: b), callerID: b, to: peer, maximumLength: 128)
            for _ in 0..<2 {
                _ = central.handleNotificationState(for: peer, isNotifying: false, error: BLESendError.disconnected)
                peripheral.handleUnsubscribe(centralID: peer)
                central.handleAcknowledgment(messageID: a, from: peer)
                peripheral.handleAcknowledgment(messageID: b, from: peer)
            }
            XCTAssertEqual(failures, [a, b])
            XCTAssertEqual(central.sendLedger.reservedBytes, 0)
            withExtendedLifetime(manager) {}
        }
    }
}
