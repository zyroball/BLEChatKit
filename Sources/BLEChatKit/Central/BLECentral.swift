//
//  BLECentral.swift
//  BLEChatKit
//
//  Created by Yuhei on 2026/11/15.
//


import Foundation
import CoreBluetooth

/// Internal radio boundary for deterministic Central lifecycle integration tests.
/// Production continues to use CBCentralManager and cached CBPeripheral objects.
@MainActor
protocol BLECentralConnectionIO: AnyObject {
    var now: TimeInterval { get }
    var isPoweredOn: Bool { get }
    func canConnect(_ id: UUID) -> Bool
    func connect(_ id: UUID)
    func cancel(_ id: UUID)
    func configure(_ id: UUID)
    func discoverServices(_ id: UUID)
    func schedule(_ work: DispatchWorkItem, due: TimeInterval)
}

@MainActor
public final class BLECentral: NSObject
{
    private struct PendingAcknowledgment {
        let messageID: UUID
        let deviceID: UUID
        let packets: [BLEOutgoingPacketQueue.OutgoingPacket]
        var retryCount: Int
    }
    
    /// メッセージの送信進捗通知
    var onSendProgress: ((
        _ messageID: UUID,
        _ deviceID: UUID,
        _ sentChunks: Int,
        _ totalChunks: Int
    ) -> Void)?

    private var pendingAcknowledgments:
        [UUID: [UUID: PendingAcknowledgment]] = [:]
    private(set) var messageAssembler = BLEMessageAssembler()

    func shareCompletedHistory(_ history: BLECompletedMessageHistory) {
        messageAssembler = BLEMessageAssembler(completedHistory: history)
    }
    var sendLedger = BLESendLedger()
    public weak var delegate: BLECentralDelegate?
    // ACK失敗通知後も書き込み中のパケットが残る場合に使用
    // 同一メッセージの失敗通知重複を防止
    private var failedMessageIDs: [UUID: Set<UUID>] = [:]
    private var invalidationTokens: [UUID: UUID] = [:]
    private var centralManager: CBCentralManager!
    private let connectionIO: BLECentralConnectionIO?
    private var discoveredPeripherals = BLEDiscoveryCache<CBPeripheral>()
    private var lastDiscoveryPrune: TimeInterval = 0
    private var writeTimeoutIDs: [UUID: UUID] = [:]
    private var acknowledgmentTimeoutTasks:
        [UUID: [UUID: Task<Void, Never>]] = [:]
    // 通知購読の設定処理中
    private var subscribingNotificationDevices = Set<UUID>()
    private var subscribingCharacteristics: [UUID: CBCharacteristic] = [:]
    // サービス探索中のデバイス
    private var discoveringServiceDevices = Set<UUID>()
    private var serviceDiscovery = BLEServiceDiscoveryState()
    // 探索中に追加のサービス変更が発生したデバイス
    private var pendingServiceRediscoveryDevices = Set<UUID>()
    // 切断処理中のデバイス
    private var disconnectingDevices: Set<UUID> = []
    public let connection = BLEConnection()
    private var messageCharacteristics:[UUID: CBCharacteristic] = [:]
    
    private var retryCounts: [UUID: Int] = [:]
    private let maxRetryCount = 3
    
    public var isScanning: Bool {
        centralManager.isScanning
    }
    
    private let outgoingPacketQueue = BLEOutgoingPacketQueue()
    
    private var writingDevices: Set<UUID> = []
    
    private var writeTimeoutTasks: [UUID: DispatchWorkItem] = [:]
    private let writeTimeout: TimeInterval = 10
    
    public override init()
    {
        connectionIO = nil
        super.init()

        centralManager = CBCentralManager(
            delegate: self,
            queue: nil
        )
    }
    
    
    // Internal offline constructor. Only connection lifecycle operations are
    // supported when a radio boundary is supplied (no ATT operations).
    init(offlineForTesting: Bool, connectionIO: BLECentralConnectionIO? = nil) {
        precondition(offlineForTesting)
        self.connectionIO = connectionIO
        super.init()
    }

    private var recovery = BLEGATTRecovery()
    private var recoveryTimers: [UUID: DispatchWorkItem] = [:]
    private var recoveryClock: TimeInterval {
        connectionIO?.now ?? ProcessInfo.processInfo.systemUptime
    }
    private var isRadioPoweredOn: Bool {
        connectionIO?.isPoweredOn ?? (centralManager?.state == .poweredOn)
    }
    private var initialConnections = BLEInitialConnectionAttempts()
    private var initialConnectionTimers: [UUID: DispatchWorkItem] = [:]
    // Retain the gate until every old-attempt terminal notification is delivered.
    private var finalizingInitialConnections: Set<UUID> = []
    // A terminal callback received reentrantly during timeout delivery must
    // wait until the timeout notification has completed.
    private var notifyingInitialTimeouts: Set<UUID> = []
    private var deferredInitialTerminations: [UUID: (error: Error?, didDisconnect: Bool)] = [:]

    private func scheduleConnectionDeadline(_ due: TimeInterval,
                                            action: @escaping @MainActor @Sendable () -> Void) -> DispatchWorkItem {
        let timer = DispatchWorkItem {
            MainActor.assumeIsolated { action() }
        }
        if let connectionIO {
            connectionIO.schedule(timer, due: due)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - recoveryClock), execute: timer)
        }
        return timer
    }

    private func cancelInitialTimer(_ id: UUID) {
        initialConnectionTimers.removeValue(forKey: id)?.cancel()
    }

    private func scheduleInitialDeadline(_ id: UUID, step: BLEInitialConnectionAttempts.Step) {
        cancelInitialTimer(id)
        guard let due = step.due else { return }
        let token = step.token
        initialConnectionTimers[id] = scheduleConnectionDeadline(due) { [weak self] in
            self?.initialConnectionDeadline(id, token: token)
        }
    }

    private func applicationDisconnectError() -> NSError {
        NSError(domain: "BLEChatKit", code: 1003,
                userInfo: [NSLocalizedDescriptionKey: "BLE connection was disconnected by the application."])
    }

    private func connectionFailureError(_ error: Error?) -> Error {
        error ?? NSError(domain: "BLEChatKit", code: 1004,
                         userInfo: [NSLocalizedDescriptionKey: "BLE connection failed before sending completed."])
    }

    private func initialTimeoutError(_ id: UUID) -> NSError {
        NSError(domain: "BLEChatKit", code: 1016,
                userInfo: [NSLocalizedDescriptionKey: "Initial BLE connection timed out.",
                           "BLEChatKitDeviceID": id.uuidString])
    }

    private func requestCancellation(_ id: UUID) {
        if let connectionIO {
            connectionIO.cancel(id)
        } else if let peripheral = discoveredPeripherals[id] {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private func initialConnectionDeadline(_ id: UUID, token: UUID) {
        guard let step = initialConnections.current(id, token: token),
              let due = step.due, isRadioPoweredOn else { return }
        let now = recoveryClock
        guard now >= due else { scheduleInitialDeadline(id, step: step); return }
        if let cancellation = initialConnections.timeout(id, token: token, now: now) {
            scheduleInitialDeadline(id, step: cancellation)
            let error = initialTimeoutError(id)
            disconnectingDevices.insert(id)
            notifyingInitialTimeouts.insert(id)
            messageAssembler.resetPendingMessages(for: id)
            failPendingMessages(for: id, error: error) {
                requestCancellation(id)
                connection.updateState(for: id, to: .disconnecting)
            }
            connection.delegate?.connectionDidFail(deviceID: id, error: error)
            notifyingInitialTimeouts.remove(id)
            if let terminal = deferredInitialTerminations.removeValue(forKey: id) {
                _ = finishInitialConnection(id, isPhysicallyDisconnected: true,
                                            error: terminal.error, didDisconnect: terminal.didDisconnect)
            }
        } else if initialConnections.expireCancellation(id, token: token, now: now) {
            cancelInitialTimer(id)
            // No callback does not prove that the request or link has ended.
#if DEBUG
            print("[BLECentral] Initial connection cancellation unconfirmed:", id)
#endif
        }
    }

    // Both native terminal callbacks share this path after validating the
    // cached CBPeripheral identity. Offline tests supply the physical state.
    @discardableResult
    func finishInitialConnection(_ id: UUID, isPhysicallyDisconnected: Bool,
                                 error: Error?, didDisconnect: Bool) -> Bool {
        if finalizingInitialConnections.contains(id) { return true }
        guard initialConnections.steps[id] != nil else { return false }
        // Ignore terminal callbacks that cannot describe the current physical state.
        guard isPhysicallyDisconnected else { return true }
        if notifyingInitialTimeouts.contains(id) {
            if deferredInitialTerminations[id] == nil {
                deferredInitialTerminations[id] = (error, didDisconnect)
            }
            return true
        }
        // Radio shutdown supersedes an outstanding initial timeout.
        if !isRadioPoweredOn { initialConnections.cancel(id) }
        guard let completion = initialConnections.finish(id, now: recoveryClock) else { return true }

        finalizingInitialConnections.insert(id)
        disconnectingDevices.insert(id)
        cancelInitialTimer(id)
        if let peripheral = discoveredPeripherals[id] {
            discoveredPeripherals.record(peripheral, for: id, now: recoveryClock)
        }
        messageAssembler.resetPendingMessages(for: id)
        let failure: Error?
        switch completion {
        case .timedOut: failure = initialTimeoutError(id)
        case .failed: failure = connectionFailureError(error)
        case .cancelled: failure = nil
        }
        let sendError = failure ?? applicationDisconnectError()
        // Finish all old-attempt notifications while reconnect is blocked.
        // The radio already confirmed termination: do not request another cancel.
        failPendingMessages(for: id, error: sendError) {
            if completion == .timedOut {
                connection.updateState(for: id, to: .disconnecting)
            }
        }
        if let failure {
            connection.delegate?.connectionDidFail(deviceID: id, error: failure)
        }
        if didDisconnect { delegate?.centralDidDisconnect(deviceID: id) }

        // Disconnected is the final notification and may synchronously start
        // the next attempt. No old-attempt state or error is published after it.
        disconnectingDevices.remove(id)
        finalizingInitialConnections.remove(id)
        connection.updateState(for: id, to: .disconnected)
        pruneDiscoveryCache(now: recoveryClock)
        return true
    }

    private func cancelAllPreparations() {
        for timer in recoveryTimers.values { timer.cancel() }
        recoveryTimers.removeAll()
        recovery.cancelAll()
    }

    private func endPreparation(_ id: UUID) {
        recoveryTimers.removeValue(forKey: id)?.cancel()
        recovery.cancel(id)
    }

    @discardableResult
    private func prepare(_ id: UUID, _ stage: BLEGATTRecovery.Stage) -> Bool {
        let now = recoveryClock
        guard let step = recovery.advance(id, to: stage, now: now) else { return false }
        recoveryTimers.removeValue(forKey: id)?.cancel()
        let token = step.token
        recoveryTimers[id] = scheduleConnectionDeadline(step.due) { [weak self] in
            self?.preparationDeadline(id, token: token)
        }
#if DEBUG
        print("[GATT] stage=\(stage) attempt=\(step.attempt) elapsed=\(Int(now - step.started))s")
#endif
        return true
    }

    private func finishRecoveryFailure(_ id: UUID) {
        guard recovery.steps[id] != nil else { return }
#if DEBUG
        print("[GATT] recovery exhausted")
#endif
        endPreparation(id)
        let error = NSError(domain: "BLEChatKit", code: 1013,
                            userInfo: [NSLocalizedDescriptionKey: "GATT preparation could not recover."])
        connection.delegate?.connectionDidFail(deviceID: id, error: error)
    }

    private func preparationDeadline(_ id: UUID, token: UUID) {
        guard let step = recovery.current(id, token: token) else { return }
        guard centralManager.state == .poweredOn else { endPreparation(id); return }
        switch step.stage {
        case .cancelling:
            // A missing disconnect callback never authorizes a second live link.
            finishRecoveryFailure(id)
        case .backoff:
            guard connection.state(for: id) == .disconnected,
                  prepare(id, .reconnect),
                  let peripheral = discoveredPeripherals[id] ??
                    centralManager.retrievePeripherals(withIdentifiers: [id]).first else {
                finishRecoveryFailure(id)
                return
            }
            beginConnection(peripheral)
        default:
            let error = NSError(domain: "BLEChatKit", code: 1014,
                                userInfo: [NSLocalizedDescriptionKey: "GATT preparation timed out."])
            failPreparation(id, error: error)
        }
    }

    private func failPreparation(_ id: UUID, error: Error) {
        guard let peripheral = discoveredPeripherals[id],
              centralManager.state == .poweredOn,
              !disconnectingDevices.contains(id),
              prepare(id, .cancelling) else { return }
#if DEBUG
        print("[GATT] failure code=\((error as NSError).code)")
#endif
        disconnectingDevices.insert(id)
        messageAssembler.resetPendingMessages(for: id)
        failPendingMessages(for: id, error: error) {
            centralManager.cancelPeripheralConnection(peripheral)
            connection.updateState(for: peripheral, to: .disconnecting)
            delegate?.centralDidBecomeNotReady(deviceID: id)
        }
    }

    /// Called only after CoreBluetooth has terminated the old link or connect request.
    private func scheduleRecovery(_ id: UUID) {
        discoveredPeripherals.remove(id)
        recentAdvertisements.removeValue(forKey: id)
        if !prepare(id, .backoff) { finishRecoveryFailure(id) }
    }

    public func disconnectAllActivePeripherals() {
        cancelAllPreparations()
        // Unconfirmed cancellations still protect the peer, but need no timer after stop.
        for id in Array(initialConnections.steps.keys) where initialConnections.steps[id]?.phase != .connecting {
            initialConnections.cancel(id)
            cancelInitialTimer(id)
        }

        let activeDeviceIDs = connection.states.keys.compactMap {
            deviceID -> UUID? in

            let state = connection.state(for: deviceID)

            guard state == .connected || state == .connecting else {
                return nil
            }

            return deviceID
        }

#if DEBUG
        print(
            "[BLECentral] Disconnecting active peripherals:",
            activeDeviceIDs.count
        )
#endif

        for deviceID in activeDeviceIDs {
            disconnect(from: deviceID)
        }
    }

    var onSignalObserved: ((BLEDevice) -> Void)?
    private var observesSignalStrength = false
    private var recentAdvertisements: [UUID: (data: NSDictionary, time: TimeInterval)] = [:]

    func setSignalObservationEnabled(_ enabled: Bool) {
        guard observesSignalStrength != enabled else { return }
        observesSignalStrength = enabled
        recentAdvertisements.removeAll()
        if centralManager.isScanning {
            stopScan()
            startScan()
        }
    }

    private func isDiscoveryProtected(_ deviceID: UUID) -> Bool {
        connection.state(for: deviceID) != .disconnected ||
            initialConnections.steps[deviceID] != nil ||
            disconnectingDevices.contains(deviceID) ||
            discoveredPeripherals[deviceID].map { $0.state != .disconnected } == true
    }

    private func pruneDiscoveryCache(now: TimeInterval) {
        let protected = Set(discoveredPeripherals.keys.filter { isDiscoveryProtected($0) })
        let removed = discoveredPeripherals.prune(now: now, protected: protected)
        for id in removed { recentAdvertisements.removeValue(forKey: id) }
        lastDiscoveryPrune = now
    }

    public func startScan()
    {
        guard let centralManager,
              centralManager.state == .poweredOn,
              !centralManager.isScanning
        else {
            return
        }

        pruneDiscoveryCache(now: ProcessInfo.processInfo.systemUptime)
        centralManager.scanForPeripherals(
            withServices: [BLEUUID.service],
            options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: observesSignalStrength
            ]
        )
    }

    public func stopScan()
    {
        recentAdvertisements.removeAll()
        centralManager?.stopScan()
        pruneDiscoveryCache(now: ProcessInfo.processInfo.systemUptime)
    }
    
    public func connect(to deviceID: UUID)
    {
        guard recovery.steps[deviceID] == nil,
              initialConnections.steps[deviceID] == nil,
              !finalizingInitialConnections.contains(deviceID),
              !notifyingInitialTimeouts.contains(deviceID),
              isRadioPoweredOn,
              connection.state(for: deviceID) == .disconnected,
              !disconnectingDevices.contains(deviceID) else { return }
        pruneDiscoveryCache(now: recoveryClock)
        if let connectionIO {
            guard connectionIO.canConnect(deviceID) else { return }
            beginInitialConnection(deviceID) { connectionIO.connect(deviceID) }
            return
        }
        // A caller may retain a discovered device ID beyond the cache lifetime.
        guard let peripheral = discoveredPeripherals[deviceID] ??
                centralManager.retrievePeripherals(withIdentifiers: [deviceID]).first,
              peripheral.state == .disconnected else { return }
        beginInitialConnection(deviceID) { issueNativeConnection(peripheral) }
    }

    private func beginInitialConnection(_ id: UUID, issueRequest: () -> Void) {
        guard let step = initialConnections.begin(id, now: recoveryClock) else { return }
        scheduleInitialDeadline(id, step: step)
        beginConnection(id, issueRequest: issueRequest)
    }

    private func issueNativeConnection(_ peripheral: CBPeripheral) {
        discoveredPeripherals.record(peripheral, for: peripheral.identifier, now: recoveryClock)
        centralManager.connect(peripheral, options: nil)
    }

    private func beginConnection(_ peripheral: CBPeripheral) {
        beginConnection(peripheral.identifier) { issueNativeConnection(peripheral) }
    }

    private func beginConnection(_ id: UUID, issueRequest: () -> Void) {
        // Issue the request before a synchronous state observer can cancel it.
        issueRequest()
        connection.updateState(for: id, to: .connecting)
        pruneDiscoveryCache(now: recoveryClock)
    }

    public func disconnect(from deviceID: UUID)
    {
        // A physically terminated attempt is already being finalized.
        guard !finalizingInitialConnections.contains(deviceID) else { return }
        endPreparation(deviceID)
        if initialConnections.steps[deviceID] != nil {
            initialConnections.cancel(deviceID)
            cancelInitialTimer(deviceID)
        }
#if DEBUG
        print("[BLECentral] Explicit disconnect requested:", deviceID)
#endif
        guard connectionIO != nil || discoveredPeripherals[deviceID] != nil else { return }

        guard connection.state(for: deviceID) == .connected
            || connection.state(for: deviceID) == .connecting
        else {
            return
        }

        // 切断処理中として登録
        disconnectingDevices.insert(deviceID)

        // 明示的な切断によって未完了となった送信を通知
        let disconnectError = applicationDisconnectError()
        
#if DEBUG
        print(
            "[BLEChatKit] Pending packets before disconnect:",
            outgoingPacketQueue.count(for: deviceID)
        )
#endif
        
#if DEBUG
        print(
            "[BLEChatKit] Pending message IDs:",
            outgoingPacketQueue.messageIDs(for: deviceID)
        )
#endif

        failPendingMessages(for: deviceID, error: disconnectError) {
            // Issue cancellation before synchronous state observers can reenter.
            requestCancellation(deviceID)
            connection.updateState(for: deviceID, to: .disconnecting)
        }
    }

    public func send(_ message: String,
                     to deviceID: UUID) throws
    {
        guard let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              messageCharacteristics[deviceID] != nil,
              !disconnectingDevices.contains(deviceID)
        else
        {
            throw BLETransportError.invalidMessage
        }

        let data = try BLETransport.encode(message)

        guard data.count <= peripheral.maximumWriteValueLength(for: .withResponse)
        else
        {
            throw BLETransportError.messageTooLarge
        }

        try enqueueDirectWrite(data, to: deviceID)
        sendNextPacket(to: deviceID)
    }

    // Direct sends retain their original UTF-8 wire format and do not wait
    // for a BLEChatKit ACK. They share the ATT writer and its capacity limit.
    func enqueueDirectWrite(_ data: Data, to deviceID: UUID) throws {
        let id = UUID()
        try sendLedger.reserve(message: id, wire: id, peer: deviceID, bytes: data.count)
        let packet = BLEOutgoingPacketQueue.OutgoingPacket(
            messageID: id, data: data, isLastChunk: false, isDirectWrite: true
        )
        outgoingPacketQueue.enqueue([packet], for: deviceID)
    }

    private func cancelAcknowledgmentTimeout(
        messageID: UUID,
        for deviceID: UUID
    ) {
        acknowledgmentTimeoutTasks[deviceID]?
            .removeValue(forKey: messageID)?
            .cancel()

        if acknowledgmentTimeoutTasks[deviceID]?.isEmpty == true {
            acknowledgmentTimeoutTasks.removeValue(forKey: deviceID)
        }
    }
    
    private func startAcknowledgmentTimeout(messageID: UUID,
                                            for deviceID: UUID)
    {
        cancelAcknowledgmentTimeout(
            messageID: messageID,
            for: deviceID
        )

        let timeout = BLEAcknowledgmentPolicy.centralWait
        guard let generation = sendLedger.generation(wire: messageID, peer: deviceID) else { return }

        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(timeout * 1_000_000_000)
            )

            guard !Task.isCancelled else {
                return
            }

            guard let self,
                  self.pendingAcknowledgments[deviceID]?[messageID] != nil,
                  self.sendLedger.generation(wire: messageID, peer: deviceID) == generation
            else {
                return
            }

#if DEBUG
            print(
                "[BLECentral] ACK timeout:",
                messageID,
                "device:",
                deviceID
            )
#endif
            self.retryPendingAcknowledgment(
                messageID: messageID,
                for: deviceID
            )
        }

        acknowledgmentTimeoutTasks[deviceID, default: [:]][messageID] = task
    }
    
    private func disconnectDueToError(from deviceID: UUID)
    {
        guard let peripheral = discoveredPeripherals[deviceID] else {
            return
        }

        guard connection.state(for: deviceID) == .connected else {
            return
        }

        guard !disconnectingDevices.contains(deviceID) else {
            return
        }

#if DEBUG
        print(
            "[BLECentral] Disconnecting due to internal error:",
            deviceID
        )
#else
        print("[BLECentral] Disconnecting due to internal error")
#endif

        disconnectingDevices.insert(deviceID)

        connection.updateState(
            for: peripheral,
            to: .disconnecting
        )

        centralManager.cancelPeripheralConnection(peripheral)
    }
    
#if DEBUG
public func debugDisableNotification(for deviceID: UUID) {

    guard let peripheral = discoveredPeripherals[deviceID],
          connection.state(for: deviceID) == .connected,
          let characteristic = messageCharacteristics[deviceID]
    else {
        print(
            "[BLECentral] Debug disable notification skipped:",
            deviceID
        )
        return
    }

    print(
        "[BLECentral] Debug disabling notification:",
        deviceID
    )

    peripheral.setNotifyValue(
        false,
        for: characteristic
    )
}
#endif
    
#if DEBUG
public func debugEnableNotification(for deviceID: UUID) {

    guard let peripheral = discoveredPeripherals[deviceID],
          connection.state(for: deviceID) == .connected,
          let characteristic = messageCharacteristics[deviceID]
    else {
        print(
            "[BLECentral] Debug enable notification skipped:",
            deviceID
        )
        return
    }

    guard !characteristic.isNotifying,
          !subscribingNotificationDevices.contains(deviceID)
    else {
        return
    }

    subscribingNotificationDevices.insert(deviceID)

    // 購読要求中のCharacteristicを記録
    subscribingCharacteristics[deviceID] = characteristic

    print("[BLECentral] Debug enabling notification:", deviceID)

    peripheral.setNotifyValue(true, for: characteristic)
}
#endif
    
    
    public func preparePackets(_ message: String,
                               to deviceID: UUID,
                               messageID: UUID = UUID()) throws -> [BLEMessagePacket]
    {
        guard let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              messageCharacteristics[deviceID] != nil
        else {
            throw BLETransportError.invalidMessage
        }

        let maximumLength =
            peripheral.maximumWriteValueLength(
                for: .withResponse
            )

        let chunkSize = min(
            maximumLength - BLEMessagePacket.headerSize,
            Int(UInt16.max)
        )

        guard chunkSize > 0 else {
            throw BLETransportError.messageTooLarge
        }

        let packets = try BLEMessagePacketBuilder.build(
            message: message,
            chunkSize: chunkSize,
            messageID: messageID
        )

        // 実際に送信可能なサイズか検証
        for packet in packets
        {
            let encodedData = try packet.encode()

            guard encodedData.count <= maximumLength
            else
            {
                throw BLETransportError.messageTooLarge
            }
        }

        return packets
    }
    
    
    private func sendAcknowledgment(messageID: UUID,
                                    to deviceID: UUID)
    {
        guard let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              messageCharacteristics[deviceID] != nil,
              !disconnectingDevices.contains(deviceID)
        else {
#if DEBUG
            print("[BLECentral] ACK enqueue skipped:", messageID)
#endif
            return
        }

        guard enqueueAcknowledgment(messageID: messageID, to: deviceID) else { return }
#if DEBUG
        print("[BLECentral] ACK enqueued:", messageID)
#endif
        sendNextPacket(to: deviceID)
    }

    // Control packets never reserve an application send or await another ACK.
    func enqueueAcknowledgment(messageID: UUID, to deviceID: UUID) -> Bool {
        guard outgoingPacketQueue.canEnqueueControl(messageID: messageID, for: deviceID) else {
            return false
        }
        let packet = BLEOutgoingPacketQueue.OutgoingPacket(
            messageID: messageID,
            data: BLEAcknowledgmentPacket(messageID: messageID).encode(),
            isLastChunk: false,
            isControl: true
        )
        outgoingPacketQueue.enqueue([packet], for: deviceID)
        return true
    }

    public func sendChunked(_ message: String,
                            to deviceID: UUID,
                            messageID: UUID = UUID()) throws
    {

        guard let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              messageCharacteristics[deviceID] != nil,
              !disconnectingDevices.contains(deviceID)
        else {
            throw BLETransportError.invalidMessage
        }

        let callerID = messageID
        let packets = try preparePackets(
            message,
            to: deviceID,
            messageID: callerID
        )

        try enqueueMessagePackets(packets, callerID: callerID, to: deviceID)
        sendNextPacket(to: deviceID)
    }

    // Shared admission path: tests can stage real packets without CoreBluetooth.
    func enqueueMessagePackets(_ packets: [BLEMessagePacket], callerID: UUID, to deviceID: UUID) throws {
#if DEBUG
        print(
            "[BLECentral] Chunk count:",
            packets.count
        )
#endif

        // 各パケットに最終チャンク情報を付与
        let outgoingPackets = try packets.enumerated().map { index, packet in

            BLEOutgoingPacketQueue.OutgoingPacket(
                messageID: packet.messageID,
                data: try packet.encode(),
                isLastChunk: index == packets.count - 1,
                chunkIndex: index,
                totalChunks: packets.count
            )
        }

        guard let messageID = outgoingPackets.first?.messageID else {
            throw BLETransportError.invalidMessage
        }

        // A terminal send may still own the in-flight ATT packet. Do not reuse its ID until drained.
        guard !outgoingPacketQueue.contains(messageID: messageID, for: deviceID) else {
            throw BLETransportError.invalidMessage
        }
        let bytes = outgoingPackets.reduce(0) { $0 + $1.data.count }
        try sendLedger.reserve(message: callerID, wire: messageID, peer: deviceID, bytes: bytes)
        let pending = PendingAcknowledgment(
            messageID: messageID,
            deviceID: deviceID,
            packets: outgoingPackets,
            retryCount: 0
        )

        pendingAcknowledgments[deviceID, default: [:]][messageID] = pending
        // デバイスごとの送信キューに追加
        outgoingPacketQueue.enqueue(outgoingPackets,
                                    for: deviceID)

    }
    
    private func cleanupConnection(for deviceID: UUID) {

        invalidationTokens.removeValue(forKey: deviceID)
        // 書き込みタイムアウトを解除
        cancelWriteTimeout(for: deviceID)

        // Direct writes have no logical ACK callback. Release their capacity
        // before discarding the physical queue.
        for id in outgoingPacketQueue.directWriteIDs(for: deviceID) {
            _ = sendLedger.finish(wire: id, peer: deviceID)
        }
        outgoingPacketQueue.clear(for: deviceID)

        // 送信中フラグを解除
        writingDevices.remove(deviceID)

        // 再送回数をリセット
        retryCounts.removeValue(forKey: deviceID)

        // Characteristicの情報を削除
        messageCharacteristics.removeValue(forKey: deviceID)

        // 通知購読中の状態を解除
        subscribingNotificationDevices.remove(deviceID)

        // 購読要求中のCharacteristicを削除
        subscribingCharacteristics.removeValue(forKey: deviceID)

        // サービス探索状態を解除
        discoveringServiceDevices.remove(deviceID)
        serviceDiscovery.clear(for: deviceID)

        // 再探索待ち状態を解除
        pendingServiceRediscoveryDevices.remove(deviceID)
        
        // ACKタイムアウトをすべて解除
        if let tasks = acknowledgmentTimeoutTasks.removeValue(
            forKey: deviceID
        ) {
            for task in tasks.values {
                task.cancel()
            }
        }

        // ACK待機中のメッセージ情報を削除
        pendingAcknowledgments.removeValue(
            forKey: deviceID
        )
        // 失敗通知済みメッセージIDを削除
        failedMessageIDs.removeValue(forKey: deviceID)
    }
    
    private func detachPendingMessages(for deviceID: UUID) -> [BLESendLedger.Failure] {
        let ids = Array(pendingAcknowledgments[deviceID]?.keys ?? [:].keys)
        cleanupConnection(for: deviceID)
        return ids.compactMap { sendLedger.prepareFailure(wire: $0, peer: deviceID) }
    }

    private func failPendingMessages(for deviceID: UUID,
                                     error: Error,
                                     beforeFailures: () -> Void = {})
    {
        let failed = detachPendingMessages(for: deviceID)
        sendLedger.deliverFailures(failed, afterStateUpdate: beforeFailures) { failure in
            delegate?.centralDidFailToSend(messageID: failure.messageID, to: failure.peer, error: error)
        }
    }

    private func sendNextPacket(to deviceID: UUID)
    {
        guard !writingDevices.contains(deviceID),
              !disconnectingDevices.contains(deviceID),
              let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              let characteristic = messageCharacteristics[deviceID],
              let packet = outgoingPacketQueue.selectNext(for: deviceID)
        else {
            return
        }
        
        // 書き込み中として登録
        writingDevices.insert(deviceID)

        // タイムアウト監視開始
        startWriteTimeout(for: deviceID)

        if packet.isLastChunk && !packet.isControl {
            sendLedger.markFinalSubmitted(wire: packet.messageID, peer: deviceID)
        }
        // パケットデータを送信
        peripheral.writeValue(packet.data,
                              for: characteristic,
                              type: .withResponse)
    }

    private func cancelWriteTimeout(for deviceID: UUID) {

        // タイムアウトタスクをキャンセル
        writeTimeoutTasks[deviceID]?.cancel()

        // タスクの管理情報を削除
        writeTimeoutTasks.removeValue(forKey: deviceID)

        // タイムアウトIDも無効化
        writeTimeoutIDs.removeValue(forKey: deviceID)
    }
    
    private func startWriteTimeout(for deviceID: UUID) {

        cancelWriteTimeout(for: deviceID)

        // 今回のタイムアウトを識別するID
        let timeoutID = UUID()

        writeTimeoutIDs[deviceID] = timeoutID

        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }

            // 古いタイムアウトタスクは処理しない
            guard self.writeTimeoutIDs[deviceID] == timeoutID else {
                return
            }

            guard let currentTask = self.writeTimeoutTasks[deviceID],
                  !currentTask.isCancelled
            else {
                return
            }

            guard self.writingDevices.contains(deviceID),
                  !self.disconnectingDevices.contains(deviceID)
            else {
                return
            }
#if DEBUG
            print("BLE write timeout:", deviceID)
#else
            print("BLE write timeout")
#endif

            // 切断処理中にする
            self.disconnectingDevices.insert(deviceID)

            if let peripheral = self.discoveredPeripherals[deviceID] {
                self.connection.updateState(
                    for: peripheral,
                    to: peripheral.state == .disconnected
                        ? .disconnected
                        : .disconnecting
                )
            }

            let error = NSError(
                domain: "BLEChatKit",
                code: 1001,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLE write operation timed out."
                ]
            )

            // キュー内の全メッセージに失敗通知
            self.failPendingMessages(
                for: deviceID,
                error: error
            )

            // cleanupConnectionで削除される場合に備えて再登録
            self.disconnectingDevices.insert(deviceID)

            // BLE接続を切断
            if let peripheral = self.discoveredPeripherals[deviceID],
               peripheral.state != .disconnected {
                self.centralManager.cancelPeripheralConnection(peripheral)
            } else {
                self.disconnectingDevices.remove(deviceID)
            }
        }

        writeTimeoutTasks[deviceID] = task

        DispatchQueue.main.asyncAfter(deadline: .now() + writeTimeout,
                                      execute: task)
    }
    
    // MARK: - ACK再送上限到達時の失敗処理
    private func failPendingAcknowledgment(messageID: UUID,
                                           for deviceID: UUID)
    {
        // ACKタイマーを解除
        cancelAcknowledgmentTimeout(
            messageID: messageID,
            for: deviceID
        )

        // ACK待機状態を削除
        guard pendingAcknowledgments[deviceID]?
            .removeValue(forKey: messageID) != nil
        else {
            return
        }

        if pendingAcknowledgments[deviceID]?.isEmpty == true {
            pendingAcknowledgments.removeValue(forKey: deviceID)
        }

        // 書き込み中の先頭パケットを保護
        let isWritingMessage =
            writingDevices.contains(deviceID) &&
            outgoingPacketQueue.peek(for: deviceID)?.isControl == false &&
            outgoingPacketQueue.peek(for: deviceID)?.messageID == messageID

        outgoingPacketQueue.removePackets(
            messageID: messageID,
            for: deviceID,
            preservingFirstPacket: isWritingMessage
        )

        let error = NSError(
            domain: "BLEChatKit",
            code: 1005,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "BLE acknowledgment retry limit reached."
            ]
        )

        // 書き込み中のパケットが残る場合のみ失敗履歴を保持
        if isWritingMessage {
            failedMessageIDs[deviceID, default: []].insert(messageID)
        }
        // アプリ側へ失敗通知
        guard let callerID = sendLedger.finish(wire: messageID, peer: deviceID) else { return }
        delegate?.centralDidFailToSend(
            messageID: callerID,
            to: deviceID,
            error: error
        )

        // 別メッセージの送信を継続
        sendNextPacket(to: deviceID)
    }
    
    private func retryPendingAcknowledgment(messageID: UUID,
                                            for deviceID: UUID)
    {
        guard var pending =
            pendingAcknowledgments[deviceID]?[messageID]
        else {
            return
        }

        guard pending.retryCount < BLEAcknowledgmentPolicy.retryLimit else {
#if DEBUG
            print(
                "[BLECentral] ACK retry limit reached:",
                messageID
            )
#else
            print("[BLECentral] ACK retry limit reached")
#endif

            failPendingAcknowledgment(
                messageID: messageID,
                for: deviceID
            )

            return
        }

        guard let peripheral = discoveredPeripherals[deviceID],
              peripheral.state == .connected,
              messageCharacteristics[deviceID] != nil,
              !disconnectingDevices.contains(deviceID)
        else {
            failPendingAcknowledgment(messageID: messageID, for: deviceID)
            return
        }

        // 再送パケットがキューに残っている場合は
        // 書き込み完了を待つ
        guard !outgoingPacketQueue.contains(
            messageID: messageID,
            for: deviceID
        ) else {
#if DEBUG
            print(
                "[BLECentral] ACK retry waiting for write completion:",
                messageID
            )
#endif

            // 既存キューの送信を継続
            sendNextPacket(to: deviceID)

            // ACKタイマーはここでは再起動しない
            // 最終チャンクの書き込み完了後に開始する
            return
        }
        
        pending.retryCount += 1

        pendingAcknowledgments[deviceID]?[messageID] = pending

#if DEBUG
        print(
            "[BLECentral] ACK retry:",
            pending.retryCount,
            "message:",
            messageID
        )
#endif

        // ACK未受信メッセージのパケットを再送キューへ登録
        outgoingPacketQueue.enqueue(
            pending.packets,
            for: deviceID
        )

        // 送信開始（送信中なら何もしない）
        sendNextPacket(to: deviceID)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLECentral: @preconcurrency CBCentralManagerDelegate
{

    public func centralManagerDidUpdateState(_ central: CBCentralManager)
    {
        let state: BLECentralState

        switch central.state
        {
        case .unknown:
            state = .unknown
        case .resetting:
            state = .resetting
        case .unsupported:
            state = .unsupported
        case .unauthorized:
            state = .unauthorized
        case .poweredOff:
            state = .poweredOff
        case .poweredOn:
            state = .poweredOn
        @unknown default:
            state = .unknown
        }

        handleRadioState(state)
    }

    func handleRadioState(_ state: BLECentralState) {
        if state != .poweredOn
        {
            let error = NSError(
                domain: "BLEChatKit",
                code: 1003,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Bluetooth is unavailable."
                ]
            )

            cancelAllPreparations()
            for timer in initialConnectionTimers.values { timer.cancel() }
            initialConnectionTimers.removeAll()
            initialConnections.cancelAll()
            deferredInitialTerminations.removeAll()
            cleanupAllConnections(error: error)
            discoveredPeripherals.removeAll()
            recentAdvertisements.removeAll()
            lastDiscoveryPrune = 0
        }

        delegate?.centralDidUpdateState(state)
    }

    public func centralManager(_ central: CBCentralManager,
                               didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any],
                               rssi RSSI: NSNumber)
    {
        guard central.state == .poweredOn else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let deviceID = peripheral.identifier
        let isNew = discoveredPeripherals[deviceID] == nil
        let cachedPeripheral = isDiscoveryProtected(deviceID) ? discoveredPeripherals[deviceID] ?? peripheral : peripheral
        discoveredPeripherals.record(cachedPeripheral, for: deviceID, now: now)
        if isNew || now - lastDiscoveryPrune >= 10 {
            pruneDiscoveryCache(now: now)
        }

        let advertisedName =
            advertisementData[CBAdvertisementDataLocalNameKey] as? String

        let device = BLEDevice(
            id: peripheral.identifier,
            name: advertisedName ?? peripheral.name,
            rssi: RSSI.intValue
        )

        if observesSignalStrength {
            let previous = recentAdvertisements[device.id]
            let advertisement = advertisementData as NSDictionary
            recentAdvertisements[device.id] = (advertisement, now)
            if let previous, now - previous.time <= 10, previous.data == advertisement {
                onSignalObserved?(device)
                return
            }
        }

        delegate?.centralDidDiscover(device)
        if observesSignalStrength {
            onSignalObserved?(device)
        }
    }

    public func centralManager(_ central: CBCentralManager,
                               didConnect peripheral: CBPeripheral)
    {
        let deviceID = peripheral.identifier
        guard discoveredPeripherals[deviceID] === peripheral else { return }
        handleConnected(deviceID, isPhysicallyConnected: peripheral.state == .connected)
    }

    // Native didConnect and the offline integration tests enter the same
    // lifecycle, state transition and GATT handoff.
    func handleConnected(_ deviceID: UUID, isPhysicallyConnected: Bool) {
        guard !finalizingInitialConnections.contains(deviceID) else { return }
        if let step = initialConnections.steps[deviceID] {
            guard isRadioPoweredOn else {
                initialConnections.cancel(deviceID)
                cancelInitialTimer(deviceID)
                return
            }
            guard isPhysicallyConnected else { return }
            switch initialConnections.connected(deviceID, now: recoveryClock) {
            case .accept:
                cancelInitialTimer(deviceID)
            case .timeout:
                initialConnectionDeadline(deviceID, token: step.token)
                return
            case .cancelAgain:
                requestCancellation(deviceID)
                return
            case nil: return
            }
        }
        guard !notifyingInitialTimeouts.contains(deviceID),
              connection.state(for: deviceID) == .connecting,
              !disconnectingDevices.contains(deviceID) else { return }

        // 再接続時に未完了メッセージが残っているか確認
        let queuedMessageIDs =
            outgoingPacketQueue.messageIDs(for: deviceID)

        let hasPendingACK =
            !(pendingAcknowledgments[deviceID]?.isEmpty ?? true)

        if !queuedMessageIDs.isEmpty || hasPendingACK {

            let error = NSError(
                domain: "BLEChatKit",
                code: 1006,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Pending messages remained when BLE reconnected."
                ]
            )

            // 未完了メッセージを失敗通知して状態をクリア
            failPendingMessages(
                for: deviceID,
                error: error
            )

        } else {

            // 未完了メッセージがなければ通常の初期化
            cleanupConnection(for: deviceID)
        }
        guard connection.state(for: deviceID) == .connecting,
              !disconnectingDevices.contains(deviceID) else { return }

        // PeripheralのDelegateを設定
        if let connectionIO {
            connectionIO.configure(deviceID)
        } else {
            guard let peripheral = discoveredPeripherals[deviceID] else { return }
            peripheral.delegate = self
        }

        // 接続状態を更新
        connection.updateState(for: deviceID, to: .connected)

        guard connection.state(for: deviceID) == .connected,
              prepare(deviceID, .services) else { return }
        // サービス探索中として登録
        discoveringServiceDevices.insert(deviceID)

        // サービス探索を開始
#if DEBUG
        print(
            "[BLECentral] discoverServices:",
            deviceID
        )
#endif

        if let connectionIO {
            connectionIO.discoverServices(deviceID)
        } else {
            discoveredPeripherals[deviceID]?.discoverServices([BLEUUID.service])
        }

#if DEBUG
        print("BLE connected:", deviceID)
#endif
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let deviceID = peripheral.identifier
        guard discoveredPeripherals[deviceID] === peripheral,
              connection.state(for: deviceID) == .connecting ||
              connection.state(for: deviceID) == .disconnecting else { return }
        if finishInitialConnection(deviceID, isPhysicallyDisconnected: peripheral.state == .disconnected,
                                   error: error, didDisconnect: false) { return }
        if let step = recovery.steps[deviceID],
           step.stage == .reconnect || step.stage == .cancelling {
            disconnectingDevices.remove(deviceID)
            cleanupConnection(for: deviceID)
            connection.updateState(for: peripheral, to: .disconnected)
            if recovery.steps[deviceID]?.token == step.token { scheduleRecovery(deviceID) }
            return
        }
        discoveredPeripherals.record(peripheral, for: deviceID, now: ProcessInfo.processInfo.systemUptime)

        // 接続失敗時は切断処理中の状態も解除
        disconnectingDevices.remove(deviceID)

        // 接続失敗時のエラーを用意
        let connectionError = connectionFailureError(error)

        // 未送信メッセージを失敗通知して通信状態を解放
        failPendingMessages(
            for: deviceID,
            error: connectionError
        )

        // 接続状態を切断済みに更新して失敗を通知
        connection.notifyFailure(
            for: peripheral,
            error: connectionError
        )
        pruneDiscoveryCache(now: ProcessInfo.processInfo.systemUptime)
    }

    public func centralManager(_ central: CBCentralManager,
                               didDisconnectPeripheral peripheral: CBPeripheral,
                               error: Error?)
    {
        let deviceID = peripheral.identifier
        guard discoveredPeripherals[deviceID] === peripheral,
              connection.state(for: deviceID) != .disconnected,
              peripheral.state == .disconnected else { return }
        if finishInitialConnection(deviceID, isPhysicallyDisconnected: true,
                                   error: error, didDisconnect: true) { return }
        let cancelled = recovery.steps[deviceID]?.stage == .cancelling ||
            recovery.steps[deviceID]?.stage == .reconnect
        let token = recovery.steps[deviceID]?.token
        if !cancelled { endPreparation(deviceID) }
        discoveredPeripherals.record(peripheral, for: deviceID, now: ProcessInfo.processInfo.systemUptime)

        disconnectingDevices.remove(deviceID)

        // サービス探索状態をクリア
        discoveringServiceDevices.remove(deviceID)
        pendingServiceRediscoveryDevices.remove(deviceID)

        // 通知購読中の状態をクリア
        subscribingNotificationDevices.remove(deviceID)

        // Characteristicを削除
        messageCharacteristics.removeValue(forKey: deviceID)

        // 切断したデバイスの分割受信バッファを破棄
        messageAssembler.resetPendingMessages(for: deviceID)

#if DEBUG
        print("[BLECentral] Disconnected:", deviceID)
#endif

        let failed = detachPendingMessages(for: deviceID)
        let disconnectError = error ?? NSError(
            domain: "BLEChatKit", code: 1002,
            userInfo: [NSLocalizedDescriptionKey: "BLE connection disconnected before sending completed."]
        )
        connection.updateState(for: peripheral, to: .disconnected)
        sendLedger.deliverFailures(failed) { failure in
            delegate?.centralDidFailToSend(messageID: failure.messageID, to: failure.peer, error: disconnectError)
        }

        if cancelled, recovery.steps[deviceID]?.token == token {
            scheduleRecovery(deviceID)
        }
        // 実際の切断エラーがある場合のみ通知
        if !cancelled, let error {
#if DEBUG
            print(
                "[BLECentral] Disconnect error:",
                error.localizedDescription
            )
#else
            print("[BLECentral] Disconnect error")
#endif

            connection.delegate?.connectionDidFail(
                deviceID: deviceID,
                error: error
            )
        }

        delegate?.centralDidDisconnect(deviceID: deviceID)
        pruneDiscoveryCache(now: ProcessInfo.processInfo.systemUptime)
    }
    
    private func cleanupAllConnections(error: Error)
    {
        // 管理中のデバイスIDを収集
        let deviceIDs = Set(
            discoveredPeripherals.keys
        ).union(
            outgoingPacketQueue.allDeviceIDs
        ).union(
            writingDevices
        ).union(
            messageCharacteristics.keys
        ).union(
            writeTimeoutTasks.keys
        ).union(
            writeTimeoutIDs.keys
        ).union(
            disconnectingDevices
        ).union(
            subscribingNotificationDevices
        ).union(
            subscribingCharacteristics.keys
        ).union(
            discoveringServiceDevices
        ).union(
            pendingServiceRediscoveryDevices
        ).union(
            retryCounts.keys
        )

        // 失敗通知に必要な情報を先に退避
        // ACK待機中のデバイスも対象に含める
        let allDeviceIDs = deviceIDs.union(
            pendingAcknowledgments.keys
        )

        let pendingMessages = allDeviceIDs.map { deviceID in
            (deviceID, Array(pendingAcknowledgments[deviceID]?.keys ?? [:].keys))
        }

        // Delegate通知より先に内部状態を解放
        for deviceID in allDeviceIDs
        {
            cleanupConnection(for: deviceID)
        }

        // 受信途中のデータを破棄
        messageAssembler.resetAllPendingMessages()

        // 切断処理中の管理情報を初期化
        disconnectingDevices.removeAll()

        // 全デバイスの接続状態を切断済みに更新
        let failedMessages = pendingMessages.flatMap { deviceID, ids in
            ids.compactMap { sendLedger.prepareFailure(wire: $0, peer: deviceID) }
        }
        sendLedger.deliverFailures(failedMessages, afterStateUpdate: {
            connection.disconnectAll()
        }) { failure in
            delegate?.centralDidFailToSend(
                messageID: failure.messageID, to: failure.peer, error: error
            )
        }
    }
}



extension BLECentral: @preconcurrency CBPeripheralDelegate
{

    public func peripheral(_ peripheral: CBPeripheral,
                           didModifyServices invalidatedServices: [CBService])
    {
        let deviceID = peripheral.identifier

#if DEBUG
        print(
            "[BLECentral] Services modified:",
            deviceID
        )
#endif

        for service in invalidatedServices {
#if DEBUG
            print(
                "[BLECentral] Invalidated service:",
                service.uuid
            )
#endif
        }

        guard discoveredPeripherals[deviceID] === peripheral,
              peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID) else { return }
        let wasDiscovering = discoveringServiceDevices.contains(deviceID)
        guard serviceDiscovery.isCurrentInvalidation(invalidatedServices, for: deviceID,
                                                      discoveringServices: wasDiscovering) else {
            return
        }

        // Coalesce repeated changes without extending an outstanding service deadline.
        guard wasDiscovering || prepare(deviceID, .services) else { return }
        // Detach internal state first, publish NotReady, then emit terminal callbacks.
        let failed = detachPendingMessages(for: deviceID)
        messageAssembler.resetPendingMessages(for: deviceID)
        let token = UUID()
        invalidationTokens[deviceID] = token
        if wasDiscovering {
            discoveringServiceDevices.insert(deviceID)
            pendingServiceRediscoveryDevices.insert(deviceID)
        }

        sendLedger.deliverFailures(failed, afterStateUpdate: {
            delegate?.centralDidInvalidateService(deviceID: deviceID)
        }) { failure in
            delegate?.centralDidFailToSend(messageID: failure.messageID, to: failure.peer,
                                           error: BLESendError.disconnected)
        }

        // Client callbacks may synchronously stop, disconnect or invalidate again.
        guard invalidationTokens[deviceID] == token,
              connection.state(for: deviceID) == .connected,
              centralManager.state == .poweredOn,
              peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID) else { return }
        invalidationTokens.removeValue(forKey: deviceID)
        guard !wasDiscovering else { return }
        discoveringServiceDevices.insert(deviceID)
        peripheral.discoverServices([BLEUUID.service])
    }
    
    // The ledger is shared with the Peripheral route. An active reservation
    // there must not make a terminal Central ATT write eligible for retry.
    func isTerminalMessageWrite(_ packet: BLEOutgoingPacketQueue.OutgoingPacket, for deviceID: UUID) -> Bool {
        !packet.isControl && !packet.isDirectWrite && (pendingAcknowledgments[deviceID]?[packet.messageID] == nil ||
            sendLedger.callerID(wire: packet.messageID, peer: deviceID) == nil)
    }

    // Direct writes have no caller message ID and must never generate a
    // logical send callback or retry a potentially already delivered raw payload.
    func completeDirectWrite(for deviceID: UUID, error: Error?) -> Bool {
        guard let packet = outgoingPacketQueue.peek(for: deviceID), packet.isDirectWrite else {
            return false
        }
        outgoingPacketQueue.dequeue(for: deviceID)
        _ = sendLedger.finish(wire: packet.messageID, peer: deviceID)
        writingDevices.remove(deviceID)
        retryCounts.removeValue(forKey: deviceID)
        if let error {
#if DEBUG
            print("[BLECentral] Direct write failed:", deviceID, error)
#else
            print("[BLECentral] Direct write failed")
#endif
        }
        return true
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didWriteValueFor characteristic: CBCharacteristic,
                           error: Error?)
    {

        guard characteristic.uuid == BLEUUID.message
        else
        {
            return
        }

        let deviceID = peripheral.identifier

        guard discoveredPeripherals[deviceID] === peripheral,
              peripheral.state == .connected,
              messageCharacteristics[deviceID] === characteristic,
              !disconnectingDevices.contains(deviceID),
              writingDevices.contains(deviceID),
              let packet = outgoingPacketQueue.peek(for: deviceID)
        else {
            return
        }

        // 書き込み応答を受信したのでタイマー解除
        cancelWriteTimeout(for: deviceID)

        if completeDirectWrite(for: deviceID, error: error) {
            sendNextPacket(to: deviceID)
            return
        }

        // A terminal logical send can still own this physical write. Do not retry it.
        if isTerminalMessageWrite(packet, for: deviceID) {
            outgoingPacketQueue.dequeue(for: deviceID)
            writingDevices.remove(deviceID)
            retryCounts.removeValue(forKey: deviceID)
            failedMessageIDs[deviceID]?.remove(packet.messageID)
            if failedMessageIDs[deviceID]?.isEmpty == true { failedMessageIDs.removeValue(forKey: deviceID) }
            sendNextPacket(to: deviceID)
            return
        }

        // MARK: - 書き込み失敗
        if let error {

            let retryCount = retryCounts[deviceID] ?? 0
            guard retryCount < maxRetryCount
            else
            {
#if DEBUG
                print("BLE send failed:", deviceID, error)
#else
                print("BLE send failed")
#endif

                disconnectingDevices.insert(deviceID)

                connection.updateState(
                    for: peripheral,
                    to: peripheral.state == .disconnected
                        ? .disconnected
                        : .disconnecting
                )

                failPendingMessages(for: deviceID, error: error)

                // 接続状態を更新して切断
                if peripheral.state != .disconnected {
                    centralManager.cancelPeripheralConnection(peripheral)
                } else {
                    disconnectingDevices.remove(deviceID)
                }
                return
            }


            retryCounts[deviceID] = retryCount + 1

#if DEBUG
            print("BLE retry:",retryCount + 1,"/",maxRetryCount)
#endif

            // 同じチャンクを再送
            startWriteTimeout(for: deviceID)

            peripheral.writeValue(packet.data,
                                  for: characteristic,
                                  type: .withResponse)

            return
        }

        // MARK: - 書き込み成功

        retryCounts.removeValue(forKey: deviceID)

        // 送信済みチャンクをキューから削除
        outgoingPacketQueue.dequeue(for: deviceID)

        // 書き込み状態を解除
        writingDevices.remove(deviceID)
        
        let generation = sendLedger.generation(wire: packet.messageID, peer: deviceID)
        // メッセージの送信進捗を通知
        if let chunkIndex = packet.chunkIndex,
           let totalChunks = packet.totalChunks,
           pendingAcknowledgments[deviceID]?[packet.messageID] != nil,
           let callerID = sendLedger.callerID(wire: packet.messageID, peer: deviceID) {
            onSendProgress?(
                callerID,
                deviceID,
                chunkIndex + 1,
                totalChunks
            )
        }

        // ACK失敗済みメッセージの書き込みが完了した場合
        if !packet.isControl, failedMessageIDs[deviceID]?.contains(packet.messageID) == true
        {

            // 失敗通知済みIDを削除
            failedMessageIDs[deviceID]?.remove(packet.messageID)

            // 空になった管理情報を削除
            if failedMessageIDs[deviceID]?.isEmpty == true
            {
                failedMessageIDs.removeValue(forKey: deviceID)
            }
        }

        if packet.isLastChunk, let generation,
           sendLedger.generation(wire: packet.messageID, peer: deviceID) == generation
        {

            // 最終チャンクの書き込み完了後、ACK待機を開始
            if pendingAcknowledgments[deviceID]?[packet.messageID] != nil
            {

                startAcknowledgmentTimeout(
                    messageID: packet.messageID,
                    for: deviceID
                )
            }
        }

        // 次のチャンクを送信
        sendNextPacket(to: deviceID)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didDiscoverServices error: Error?)
    {
        let deviceID = peripheral.identifier

        // Ignore callbacks from disconnected or superseded discovery requests.
        guard discoveredPeripherals[deviceID] === peripheral,
              peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID),
              recovery.steps[deviceID]?.stage == .services,
              discoveringServiceDevices.remove(deviceID) != nil else { return }

        // 探索中にサービス変更が発生していた場合
        if pendingServiceRediscoveryDevices.remove(deviceID) != nil {

            // 再探索中として登録
            discoveringServiceDevices.insert(deviceID)

#if DEBUG
            print(
                "[BLECentral] Executing pending rediscovery:",
                deviceID
            )
#endif

            peripheral.discoverServices([
                BLEUUID.service
            ])

            return
        }

        guard error == nil,
              let services = peripheral.services
        else {
#if DEBUG
            print(
                "[BLECentral] Service discovery failed:",
                String(describing: error)
            )
#else
            print("[BLECentral] Service discovery failed")
#endif

            let discoveryError = error ?? NSError(
                domain: "BLEChatKit",
                code: 1008,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLEChatKit service discovery failed."
                ]
            )

            failPreparation(deviceID, error: discoveryError)

            return
        }

#if DEBUG
        print(
            "[BLECentral] Service count:",
            services.count
        )
#endif

        for service in services {
#if DEBUG
            print(
                "[BLECentral] Service UUID:",
                service.uuid
            )
#endif
        }
        
        guard let service = services.first(where: { $0.uuid == BLEUUID.service }) else {
#if DEBUG
            print("[BLECentral] BLEChatKit service not found:", deviceID)
#endif

            let serviceError = NSError(
                domain: "BLEChatKit",
                code: 1007,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLEChatKit service was not found."
                ]
            )

            failPreparation(deviceID, error: serviceError)

            return
        }
        
        guard prepare(deviceID, .characteristics) else { return }
        serviceDiscovery.begin(service, for: deviceID)
        peripheral.discoverCharacteristics([BLEUUID.message], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didDiscoverCharacteristicsFor service: CBService,
                           error: Error?)
    {
        let deviceID = peripheral.identifier
        guard discoveredPeripherals[deviceID] === peripheral,
              peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID),
              recovery.steps[deviceID]?.stage == .characteristics,
              serviceDiscovery.acceptDiscovery(service, for: deviceID) else { return }
        guard error == nil,
              let characteristics = service.characteristics
        else {

#if DEBUG
            print(
                "[BLECentral] Characteristic discovery failed:",
                String(describing: error)
            )
#else
            print("[BLECentral] Characteristic discovery failed")
#endif

            let discoveryError = error ?? NSError(
                domain: "BLEChatKit",
                code: 1009,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLEChatKit characteristic discovery failed."
                ]
            )

            failPreparation(deviceID, error: discoveryError)

            return
        }

        guard characteristics.contains(where: {
            $0.uuid == BLEUUID.message
        }) else {
#if DEBUG
            print("[BLECentral] Message characteristic not found:", deviceID)
#endif

            let characteristicError = NSError(
                domain: "BLEChatKit",
                code: 1010,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLEChatKit message characteristic was not found."
                ]
            )

            failPreparation(deviceID, error: characteristicError)

            return
        }

        for characteristic in characteristics
        where characteristic.uuid == BLEUUID.message {

            guard characteristic.properties.contains(.notify),
                  characteristic.properties.contains(.write)
            else {
#if DEBUG
                print(
                    "[BLECentral] Required properties not supported:",
                    deviceID
                )
#endif

                let propertyError = NSError(
                    domain: "BLEChatKit",
                    code: 1011,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "BLEChatKit required characteristic properties are not supported."
                    ]
                )

                failPreparation(deviceID, error: propertyError)

                return
            }
            guard prepare(deviceID, .subscribe) else { return }
            // 現在のCharacteristicを記録
            messageCharacteristics[deviceID] = characteristic

            // 通知購読中のCharacteristicを確認
            if subscribingNotificationDevices.contains(deviceID) {

                if let subscribingCharacteristic =
                    subscribingCharacteristics[deviceID] {

                    // 同じCharacteristicなら重複購読しない
                    if subscribingCharacteristic === characteristic {

#if DEBUG
                        print(
                            "[BLECentral] Notification subscription pending:",
                            deviceID
                        )
#endif

                        continue
                    }

                    // 別のCharacteristicに変更された
#if DEBUG
                    print(
                        "[BLECentral] Characteristic changed while subscribing:",
                        deviceID
                    )
#endif

                } else {

#if DEBUG
                    print(
                        "[BLECentral] Subscription state inconsistent:",
                        deviceID
                    )
#endif
                }

                // 古い購読待機状態を解除
                subscribingCharacteristics.removeValue(forKey: deviceID)
                subscribingNotificationDevices.remove(deviceID)
            }

            // すでに通知購読済みなら再要求しない
            guard !characteristic.isNotifying else {
#if DEBUG
                print(
                    "[BLECentral] Already notifying:",
                    deviceID
                )
#endif

                if peripheral.state == .connected,
                   !disconnectingDevices.contains(deviceID) {
                    endPreparation(deviceID)
                    delegate?.centralDidBecomeReady(deviceID: deviceID)
                } else {
#if DEBUG
                    print(
                        "[BLECentral] Ready skipped (disconnected):",
                        deviceID
                    )
#endif
                }

                continue
            }

            // 通知購読処理中として登録
            subscribingNotificationDevices.insert(deviceID)

            // 購読対象のCharacteristicを記録
            subscribingCharacteristics[deviceID] = characteristic

#if DEBUG
            print("[BLECentral] setNotifyValue:", deviceID)
#endif

            // 通知購読開始
            peripheral.setNotifyValue(
                true,
                for: characteristic
            )
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral,
                           didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?)
    {
        let deviceID = peripheral.identifier
        
#if DEBUG
        print("[BLECentral] Notification state updated:", deviceID)
        print("[BLECentral] Characteristic UUID:", characteristic.uuid)
        print("[BLECentral] Is notifying:", characteristic.isNotifying)
#endif
        
        // 対象Characteristic以外は処理しない
        guard characteristic.uuid == BLEUUID.message,
              discoveredPeripherals[deviceID] === peripheral,
              peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID) else {
            return
        }

        guard let currentCharacteristic = messageCharacteristics[deviceID],
              currentCharacteristic === characteristic
        else {
#if DEBUG
            print(
                "[BLECentral] Ignoring stale notification callback:",
                deviceID
            )
#endif
            
            return
        }
        
        // 現在のCharacteristicの購読完了
        // 購読待機中のCharacteristicと一致する場合だけ解除
        if let subscribingCharacteristic = subscribingCharacteristics[deviceID],
           subscribingCharacteristic === characteristic {

            subscribingCharacteristics.removeValue(forKey: deviceID)
            subscribingNotificationDevices.remove(deviceID)
        }

        if recovery.steps[deviceID]?.stage == .subscribe {
            guard error == nil, characteristic.isNotifying else {
                failPreparation(deviceID, error: error ?? NSError(
                    domain: "BLEChatKit", code: 1012,
                    userInfo: [NSLocalizedDescriptionKey: "BLEChatKit notification was disabled."]))
                return
            }
            endPreparation(deviceID)
        }
        guard handleNotificationState(for: deviceID,
                                      isNotifying: characteristic.isNotifying,
                                      error: error) else { return }
        
        guard peripheral.state == .connected,
              !disconnectingDevices.contains(deviceID)
        else {
#if DEBUG
            print(
                "[BLECentral] Ready skipped (disconnected):",
                deviceID
            )
#endif
            return
        }

        delegate?.centralDidBecomeReady(deviceID: deviceID)
    }
    
    // Actual ACK cleanup and terminal callback, including in-flight protection.
    func handleAcknowledgment(messageID: UUID, from deviceID: UUID) {
        guard let pending =
            pendingAcknowledgments[deviceID]?[messageID],
              sendLedger.canAcceptACK(wire: messageID, peer: deviceID)
        else {
#if DEBUG
            print(
                "[BLECentral] Unknown ACK:",
                messageID,
                "from:",
                deviceID
            )
#endif
            return
        }

#if DEBUG
        print(
            "[BLECentral] ACK matched:",
            pending.messageID,
            "from:",
            deviceID
        )
#endif
        
        cancelAcknowledgmentTimeout(
            messageID: messageID,
            for: deviceID
        )
        
        // 現在書き込み中のパケットがACK対象か確認
        let isWritingAcknowledgedMessage =
            writingDevices.contains(deviceID) &&
            outgoingPacketQueue.peek(for: deviceID)?.isControl == false &&
            outgoingPacketQueue.peek(for: deviceID)?.messageID == messageID

        // ACK済みメッセージの未送信パケットを削除
        // 書き込み中の先頭パケットだけは保持する
        outgoingPacketQueue.removePackets(
            messageID: messageID,
            for: deviceID,
            preservingFirstPacket: isWritingAcknowledgedMessage
        )

        pendingAcknowledgments[deviceID]?
            .removeValue(forKey: messageID)

        if pendingAcknowledgments[deviceID]?.isEmpty == true {
            pendingAcknowledgments.removeValue(forKey: deviceID)
        }
        
        // ACK受信をもって送信完了とする
        guard let callerID = sendLedger.finish(wire: messageID, peer: deviceID) else { return }
        delegate?.centralDidFinishSending(
            messageID: callerID,
            to: deviceID
        )

        // ACK済みパケットの削除後、
        // 書き込み中でなければ次のメッセージを送信
        sendNextPacket(to: deviceID)
    }

    /// Shared by the real callback and offline integration tests after the
    /// callback's characteristic identity has been validated.
    @discardableResult
    func handleNotificationState(for deviceID: UUID, isNotifying: Bool, error: Error?) -> Bool {
        if let error {
#if DEBUG
            print(
                "[BLECentral] Notification error:",
                error
            )
#else
            print("[BLECentral] Notification error")
#endif

            failPendingMessages(for: deviceID, error: error) {
                // Internal state is detached; publish route removal before failure.
                delegate?.centralDidBecomeNotReady(deviceID: deviceID)
                disconnectDueToError(from: deviceID)
            }

            return false
        }
        
        guard isNotifying else {
#if DEBUG
            print(
                "[BLECentral] Notification disabled:",
                deviceID
            )
#endif

            let notificationError = NSError(
                domain: "BLEChatKit",
                code: 1012,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "BLEChatKit notification was disabled."
                ]
            )

            failPendingMessages(for: deviceID, error: notificationError) {
                // Internal state is detached; publish route removal before failure.
                delegate?.centralDidBecomeNotReady(deviceID: deviceID)
                disconnectDueToError(from: deviceID)
            }
            return false
        }
        
        return true
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didUpdateValueFor characteristic: CBCharacteristic,
                           error: Error?)
    {
#if DEBUG
        print(
            "[BLECentral] didUpdateValueFor:",
            characteristic.uuid,
            "bytes:",
            characteristic.value?.count ?? 0,
            "error:",
            String(describing: error)
        )
#else
        if error != nil {
            print("[BLECentral] Notification receive failed")
        }
#endif
        
        guard error == nil,
              characteristic.uuid == BLEUUID.message,
              discoveredPeripherals[peripheral.identifier] === peripheral,
              messageCharacteristics[peripheral.identifier] === characteristic,
              peripheral.state == .connected,
              !disconnectingDevices.contains(peripheral.identifier),
              let data = characteristic.value
        else
        {
            return
        }

        do
        {
            // ACKパケットを受信した場合
            if BLEAcknowledgmentPacket.isPacket(data) {
                let ack = try BLEAcknowledgmentPacket.decode(from: data)

                let deviceID = peripheral.identifier

                handleAcknowledgment(messageID: ack.messageID, from: deviceID)
                return
            }
            // 分割パケットとしてデコード
            if BLEMessagePacket.isPacket(data)
            {
                let packet = try BLEMessagePacket.decode(from: data)
                
                // 受信完了済みのメッセージは重複処理しない
                if let duplicate = messageAssembler.duplicateDisposition(packet, from: peripheral.identifier) {
                    if duplicate == .acknowledge {
#if DEBUG
                        print("[BLECentral] Duplicate message, re-ACK:", packet.messageID)
#endif
                        sendAcknowledgment(messageID: packet.messageID, to: peripheral.identifier)
                    }
                    return
                }
                
                guard let restoredData = messageAssembler.append(packet,
                                                                 from: peripheral.identifier)
                else
                {
                    return
                }
                
                let message = try BLETransport.decode(restoredData)
                
                // デコード成功後に完成済みとして登録
                messageAssembler.markMessageCompleted(
                    messageID: packet.messageID,
                    from: peripheral.identifier
                )
                
                delegate?.centralDidReceiveMessage(
                    message,
                    from: peripheral.identifier
                )

                // 受信完了ACKをCentralからPeripheralへ返信
                sendAcknowledgment(
                    messageID: packet.messageID,
                    to: peripheral.identifier
                )
            }
            else
            {
                let message = try BLETransport.decode(data)

                delegate?.centralDidReceiveMessage(message,
                                                   from: peripheral.identifier)
            }
        }
        catch
        {
#if DEBUG
            print("BLE message decode error: \(error)")
#else
            print("BLE message decode error")
#endif
        }
    }
}


/// The service object, rather than its UUID, identifies a characteristic
/// discovery request. Keep the accepted service until it is invalidated.
struct BLEServiceDiscoveryState {
    private struct Request {
        let service: CBService
        var awaitingCharacteristics: Bool
    }
    private var requests: [UUID: Request] = [:]

    mutating func begin(_ service: CBService, for peer: UUID) {
        requests[peer] = Request(service: service, awaitingCharacteristics: true)
    }

    mutating func acceptDiscovery(_ service: CBService, for peer: UUID) -> Bool {
        guard let request = requests[peer], request.service === service,
              request.awaitingCharacteristics else { return false }
        requests[peer]?.awaitingCharacteristics = false
        return true
    }

    func isCurrentInvalidation(_ services: [CBService], for peer: UUID,
                               discoveringServices: Bool) -> Bool {
        if let request = requests[peer] {
            return services.contains { $0 === request.service }
        }
        return discoveringServices && services.contains { $0.uuid == BLEUUID.service }
    }

    mutating func clear(for peer: UUID) {
        requests.removeValue(forKey: peer)
    }
}


/// Retain active peers separately from the bounded idle discovery history.
/// Expiry is checked on scan/connection activity, without a periodic timer.
struct BLEDiscoveryCache<Value> {
    private struct Entry {
        let value: Value
        let lastSeen: TimeInterval
        let order: UInt64
    }
    private var entries: [UUID: Entry] = [:]
    private var sequence: UInt64 = 0
    private let idleLimit: Int
    private let idleLifetime: TimeInterval

    init(idleLimit: Int = 512, idleLifetime: TimeInterval = 300) {
        self.idleLimit = idleLimit
        self.idleLifetime = idleLifetime
    }

    var keys: [UUID] { Array(entries.keys) }
    subscript(id: UUID) -> Value? { entries[id]?.value }

    mutating func record(_ value: Value, for id: UUID, now: TimeInterval) {
        sequence &+= 1
        entries[id] = Entry(value: value, lastSeen: now, order: sequence)
    }

    @discardableResult
    mutating func prune(now: TimeInterval, protected: Set<UUID>) -> [UUID] {
        let idle = entries.filter { !protected.contains($0.key) }
        let expired = idle.filter { now - $0.value.lastSeen >= idleLifetime }.map { $0.key }
        let remaining = idle.filter { now - $0.value.lastSeen < idleLifetime }
        let overflow = max(0, remaining.count - idleLimit)
        let oldest = overflow > 0
            ? remaining.sorted { $0.value.order < $1.value.order }.prefix(overflow).map { $0.key }
            : []
        let removed = expired + oldest
        for id in removed { entries.removeValue(forKey: id) }
        return removed
    }

    mutating func remove(_ id: UUID) { entries.removeValue(forKey: id) }

    mutating func removeAll() {
        entries.removeAll()
        sequence = 0
    }
}
