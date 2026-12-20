import XCTest
@testable import BLEChatKit

final class BLETransportQualityTests: XCTestCase {
    func testAdvertisingSlowStopAndTimeoutOnce() {
        var restart = BLEAdvertisingRestart()
        let first = restart.begin()
        XCTAssertEqual(restart.poll(first, advertising: true, nameChanged: true), .wait)
        XCTAssertEqual(restart.poll(first, advertising: false, nameChanged: true), .start)
        XCTAssertEqual(restart.poll(first, advertising: false, nameChanged: true), .ignore)
        let second = restart.begin()
        for _ in 0..<10 {
            XCTAssertEqual(restart.poll(second, advertising: true, nameChanged: true), .wait)
        }
        XCTAssertEqual(restart.poll(second, advertising: true, nameChanged: true), .timeout)
        XCTAssertEqual(restart.poll(second, advertising: true, nameChanged: true), .ignore)
    }

    func testNewNameAndLifecycleInvalidatePolls() {
        var restart = BLEAdvertisingRestart()
        let old = restart.begin()
        let latest = restart.begin()
        XCTAssertEqual(restart.poll(old, advertising: false, nameChanged: true), .ignore)
        for _ in 0..<10 {
            XCTAssertEqual(restart.poll(latest, advertising: true, nameChanged: false), .wait)
        }
        XCTAssertEqual(restart.poll(latest, advertising: true, nameChanged: false), .ignore)
        let stopped = restart.begin()
        restart.cancel()
        let resumed = restart.begin()
        XCTAssertEqual(restart.poll(stopped, advertising: false, nameChanged: true), .ignore)
        XCTAssertEqual(restart.poll(resumed, advertising: false, nameChanged: true), .start)
    }

    func testBufferReleasesHeadBeforeCompacting() {
        var buffer: BLEPacketBuffer<NSObject> = []
        weak var old: NSObject?
        do {
            let item = NSObject()
            old = item
            buffer.append(item)
        }
        buffer.append(NSObject())
        buffer.remove(at: 0)
        XCTAssertNil(old)
        XCTAssertEqual(buffer.count, 1)
    }

    func testLargeQueueAcrossCompactionsDeletionAndRetry() {
        typealias Packet = BLEOutgoingPacketQueue.OutgoingPacket
        let queue = BLEOutgoingPacketQueue()
        let a = UUID(), b = UUID(), id = UUID(), other = UUID()
        let packets = (0..<4096).map {
            Packet(messageID: id, data: Data(), isLastChunk: $0 == 4095, chunkIndex: $0)
        }
        queue.enqueue(packets, for: a)
        queue.enqueue(packets, for: b)
        for i in 0..<3000 {
            XCTAssertEqual(queue.selectNext(for: a)?.chunkIndex, i)
            XCTAssertEqual(queue.dequeue(for: a)?.chunkIndex, i)
        }
        queue.enqueue([Packet(messageID: other, data: Data(), isLastChunk: true, isControl: true)], for: a)
        XCTAssertEqual(queue.selectNext(for: a)?.messageID, other)
        XCTAssertTrue(queue.dequeue(for: a)!.isControl)
        queue.removePackets(messageID: id, for: a, preservingFirstPacket: true)
        XCTAssertEqual(queue.dequeue(for: a)?.chunkIndex, 3000)
        queue.enqueue(packets, for: a)
        for i in packets.indices {
            XCTAssertEqual(queue.dequeue(for: a)?.chunkIndex, i)
        }
        XCTAssertNil(queue.dequeue(for: a))
        XCTAssertEqual(queue.count(for: b), 4096)
        XCTAssertEqual(queue.allDeviceIDs, [b])
    }

    func testConnectedAndReadyAcrossBothRoutes() async {
        await MainActor.run {
            let manager = BLEChatManager(central: BLECentral(offlineForTesting: true),
                                         peripheral: BLEPeripheral(offlineForTesting: true))
            manager.start()
            let peer = UUID()
            manager.connectionDidChangeState(deviceID: peer, state: .connected)
            XCTAssertEqual(manager.connectionState(for: peer), .connected)
            XCTAssertFalse(manager.isReady(for: peer))
            manager.centralDidBecomeReady(deviceID: peer)
            XCTAssertTrue(manager.isReady(for: peer))
            manager.peripheralDidSubscribe(centralID: peer)
            manager.connectionDidChangeState(deviceID: peer, state: .disconnecting)
            XCTAssertEqual(manager.connectionState(for: peer), .connected)
            XCTAssertTrue(manager.isReady(for: peer))
            manager.connectionDidChangeState(deviceID: peer, state: .disconnected)
            XCTAssertEqual(manager.connectionState(for: peer), .connected)
            manager.peripheralDidUnsubscribe(centralID: peer)
            XCTAssertEqual(manager.connectionState(for: peer), .disconnected)
            XCTAssertFalse(manager.isReady(for: peer))
        }
    }
}
