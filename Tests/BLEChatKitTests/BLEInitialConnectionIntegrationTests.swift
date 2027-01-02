import Foundation
import XCTest
@testable import BLEChatKit

// Substitute only radio I/O and time. BLECentral, BLEConnection, the send
// ledger, BLEChatManager, and their public delegate paths are real instances.
@MainActor
private final class InitialConnectionRadio: BLECentralConnectionIO {
    enum Physical: Equatable { case disconnected, connecting, connected, disconnecting }
    var now: TimeInterval = 0
    var isPoweredOn = true
    var physical: [UUID: Physical] = [:]
    var connects: [UUID] = []
    var cancels: [UUID] = []
    var configurations: [UUID] = []
    var discoveries: [UUID] = []
    private var scheduled: [(due: TimeInterval, work: DispatchWorkItem)] = []

    func canConnect(_ id: UUID) -> Bool {
        (physical[id] ?? .disconnected) == .disconnected
    }

    func connect(_ id: UUID) {
        connects.append(id)
        physical[id] = .connecting
    }

    func cancel(_ id: UUID) {
        cancels.append(id)
        physical[id] = .disconnecting
    }

    func configure(_ id: UUID) { configurations.append(id) }
    func discoverServices(_ id: UUID) { discoveries.append(id) }

    func schedule(_ work: DispatchWorkItem, due: TimeInterval) {
        scheduled.append((due, work))
    }

    var pendingDeadlines: [TimeInterval] {
        scheduled.filter { !$0.work.isCancelled }.map { $0.due }.sorted()
    }

    func advance(to time: TimeInterval) {
        now = time
        while let index = scheduled.indices.filter({ scheduled[$0].due <= now })
            .min(by: { scheduled[$0].due < scheduled[$1].due }) {
            let item = scheduled.remove(at: index)
            if !item.work.isCancelled { item.work.perform() }
        }
    }

    func succeed(_ id: UUID, central: BLECentral) {
        physical[id] = .connected
        central.handleConnected(id, isPhysicallyConnected: true)
    }

    @discardableResult
    func terminate(_ id: UUID, central: BLECentral, error: Error? = nil,
                   didDisconnect: Bool = true) -> Bool {
        physical[id] = .disconnected
        return central.finishInitialConnection(id, isPhysicallyDisconnected: true,
                                               error: error, didDisconnect: didDisconnect)
    }
}

@MainActor
private final class InitialConnectionObserver: BLEChatManagerDelegate {
    enum Event: Equatable {
        case state(BLEConnectionState)
        case failure(Int)
        case ready
        case notReady
    }

    var events: [Event] = []
    var errors: [NSError] = []
    var onState: ((UUID, BLEConnectionState) -> Void)?
    var onFailure: ((NSError) -> Void)?

    func chatManagerDidUpdateBluetoothState(_ state: BLECentralState) {}
    func chatManagerDidDiscover(_ device: BLEDevice) {}
    func chatManagerDidReceiveMessage(_ message: String, from deviceID: UUID) {}

    func chatManagerDidChangeConnectionState(deviceID: UUID, state: BLEConnectionState) {
        events.append(.state(state))
        onState?(deviceID, state)
    }

    func chatManagerDidBecomeReady(deviceID: UUID) { events.append(.ready) }
    func chatManagerDidBecomeNotReady(deviceID: UUID) { events.append(.notReady) }

    func chatManagerDidFail(_ error: Error) {
        let nsError = error as NSError
        errors.append(nsError)
        events.append(.failure(nsError.code))
        onFailure?(nsError)
    }
}

final class BLEInitialConnectionIntegrationTests: XCTestCase {
    @MainActor
    private static func makeSystem() -> (InitialConnectionRadio, BLECentral, BLEChatManager, InitialConnectionObserver) {
        let radio = InitialConnectionRadio()
        let central = BLECentral(offlineForTesting: true, connectionIO: radio)
        let manager = BLEChatManager(central: central,
                                     peripheral: BLEPeripheral(offlineForTesting: true))
        let observer = InitialConnectionObserver()
        manager.delegate = observer
        manager.start()
        return (radio, central, manager, observer)
    }

    // QA-001: terminal callback wins the race against the deadline work item.
    func testTerminalAtDeadlineNotifiesFailureBeforeSynchronousRetry() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            observer.onFailure = { _ in
                manager.connect(to: id) // Must still be blocked.
                manager.disconnect(from: id) // Already physically terminated.
                XCTAssertEqual(radio.connects, [id])
            }
            observer.onState = { peer, state in
                if state == .disconnected { manager.connect(to: peer) }
            }
            manager.connect(to: id)
            radio.now = 10
            XCTAssertTrue(radio.terminate(id, central: central, didDisconnect: false))
            XCTAssertEqual(observer.events, [
                .state(.connecting), .state(.disconnecting), .failure(1016),
                .state(.disconnected), .state(.connecting)
            ])
            XCTAssertEqual(radio.connects, [id, id])
            XCTAssertTrue(radio.cancels.isEmpty)
            XCTAssertEqual(observer.errors.first?.domain, "BLEChatKit")
            XCTAssertEqual(observer.errors.first?.userInfo["BLEChatKitDeviceID"] as? String, id.uuidString)
            radio.advance(to: 10)
            XCTAssertEqual(observer.errors.count, 1)
            XCTAssertEqual(radio.pendingDeadlines, [20])
        }
    }

    func testEarlyFailureAlsoPrecedesRetryAndPreservesUnderlyingError() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            observer.onState = { peer, state in
                if state == .disconnected { manager.connect(to: peer) }
            }
            manager.connect(to: id)
            radio.now = 2
            let error = NSError(domain: "TestRadio", code: 42, userInfo: nil)
            radio.terminate(id, central: central, error: error, didDisconnect: false)
            XCTAssertEqual(observer.events, [
                .state(.connecting), .failure(42), .state(.disconnected), .state(.connecting)
            ])
            XCTAssertEqual(observer.errors.first?.domain, "TestRadio")
            XCTAssertEqual(radio.connects, [id, id])
            XCTAssertTrue(radio.cancels.isEmpty)
        }
    }

    func testTimerRequestsCancellationOnceAndBlocksRetryUntilTerminal() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            manager.connect(to: id)
            manager.connect(to: id)
            radio.advance(to: 9.999)
            XCTAssertTrue(radio.cancels.isEmpty)
            radio.advance(to: 10)
            XCTAssertEqual(radio.cancels, [id])
            XCTAssertEqual(observer.events, [.state(.connecting), .state(.disconnecting), .failure(1016)])
            radio.advance(to: 15)
            manager.connect(to: id)
            XCTAssertEqual(radio.connects, [id])
            XCTAssertTrue(radio.pendingDeadlines.isEmpty)
            XCTAssertTrue(radio.terminate(id, central: central))
            XCTAssertFalse(radio.terminate(id, central: central))
            XCTAssertEqual(observer.errors.count, 1)
            manager.connect(to: id)
            XCTAssertEqual(radio.connects, [id, id])
            XCTAssertEqual(radio.pendingDeadlines, [25])
            // An old terminal callback cannot finish a physically connecting peer.
            XCTAssertTrue(central.finishInitialConnection(id, isPhysicallyDisconnected: false,
                                                         error: nil, didDisconnect: true))
            XCTAssertEqual(manager.connectionState(for: id), .connecting)
            XCTAssertEqual(observer.errors.count, 1)
            XCTAssertEqual(radio.pendingDeadlines, [25])
        }
    }

    func testLateSuccessNeverConfiguresOrDiscoversGATT() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            manager.connect(to: id)
            radio.now = 10
            radio.succeed(id, central: central)
            XCTAssertEqual(radio.cancels, [id])
            radio.succeed(id, central: central)
            XCTAssertEqual(radio.cancels, [id, id])
            XCTAssertTrue(radio.configurations.isEmpty)
            XCTAssertTrue(radio.discoveries.isEmpty)
            XCTAssertFalse(manager.isReady(for: id))
            XCTAssertEqual(observer.errors.count, 1)
            radio.terminate(id, central: central)
            XCTAssertEqual(observer.errors.count, 1)
        }
    }

    func testSuccessfulConnectHandsOffToGATTAndCancelsInitialTimer() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            manager.connect(to: id)
            radio.now = 9
            radio.succeed(id, central: central)
            XCTAssertEqual(radio.configurations, [id])
            XCTAssertEqual(radio.discoveries, [id])
            XCTAssertEqual(radio.pendingDeadlines, [19]) // GATT only.
            radio.advance(to: 10)
            XCTAssertTrue(observer.errors.isEmpty)
            XCTAssertTrue(radio.cancels.isEmpty)
            XCTAssertEqual(manager.connectionState(for: id), .connected)
            XCTAssertFalse(manager.isReady(for: id)) // GATT not yet ready.
            manager.stop()
            XCTAssertTrue(radio.pendingDeadlines.isEmpty)
        }
    }

    func testManagerStopCancelsInitialAndGraceDeadlines() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let a = UUID(), b = UUID()
            manager.connect(to: a)
            radio.advance(to: 2)
            manager.connect(to: b)
            radio.advance(to: 10)
            XCTAssertEqual(observer.errors.map { $0.code }, [1016])
            manager.stop()
            XCTAssertTrue(radio.pendingDeadlines.isEmpty)
            XCTAssertEqual(Set(radio.cancels), Set([a, b]))
            XCTAssertEqual(radio.cancels.count, 2)
            radio.advance(to: 30)
            radio.terminate(a, central: central)
            radio.terminate(b, central: central)
            XCTAssertEqual(observer.errors.count, 1)
            XCTAssertEqual(manager.connectionState(for: a), .disconnected)
            XCTAssertEqual(manager.connectionState(for: b), .disconnected)
        }
    }

    func testManualDisconnectAndRadioOffDoNotCreateTimeout() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let a = UUID(), b = UUID()
            manager.connect(to: a)
            manager.connect(to: b)
            manager.disconnect(from: a)
            XCTAssertEqual(radio.cancels, [a])
            radio.isPoweredOn = false
            central.handleRadioState(.poweredOff)
            XCTAssertTrue(radio.pendingDeadlines.isEmpty)
            radio.advance(to: 20)
            XCTAssertTrue(observer.errors.isEmpty)
            XCTAssertEqual(manager.connectionState(for: a), .disconnected)
            XCTAssertEqual(manager.connectionState(for: b), .disconnected)
        }
    }

    func testPeripheralReadySurvivesCentralTimeoutAndCancellation() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            manager.peripheralDidSubscribe(centralID: id)
            manager.connect(to: id)
            radio.advance(to: 10)
            XCTAssertTrue(manager.isReady(for: id))
            radio.terminate(id, central: central)
            XCTAssertTrue(manager.isReady(for: id))
            XCTAssertEqual(manager.connectionState(for: id), .connected)
            XCTAssertFalse(observer.events.contains(.notReady))
            XCTAssertEqual(observer.errors.count, 1)
        }
    }

    func testTerminalReentrantDuringTimeoutNotificationWaitsForFailure() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            observer.onState = { peer, state in
                if state == .disconnecting {
                    radio.terminate(peer, central: central)
                } else if state == .disconnected {
                    manager.connect(to: peer)
                }
            }
            manager.connect(to: id)
            radio.advance(to: 10)
            XCTAssertEqual(observer.events, [
                .state(.connecting), .state(.disconnecting), .failure(1016),
                .state(.disconnected), .state(.connecting)
            ])
            XCTAssertEqual(radio.connects, [id, id])
            XCTAssertEqual(radio.cancels, [id])
            XCTAssertEqual(radio.pendingDeadlines, [20])
        }
    }

    func testStopReentrantFromFailureDoesNotCancelAgainOrLoseTerminalState() async {
        await MainActor.run {
            let (radio, central, manager, observer) = Self.makeSystem()
            let id = UUID()
            observer.onFailure = { _ in manager.stop() }
            manager.connect(to: id)
            radio.now = 10
            radio.terminate(id, central: central)
            XCTAssertEqual(observer.events, [
                .state(.connecting), .state(.disconnecting), .failure(1016), .state(.disconnected)
            ])
            XCTAssertTrue(radio.cancels.isEmpty)
            XCTAssertTrue(radio.pendingDeadlines.isEmpty)
        }
    }
}
