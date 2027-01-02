//
//  BLEPeripheral.swift
//  BLEChatKit
//
//  Created by Yuhei on 2026/11/15.
//


import Foundation
import CoreBluetooth

@MainActor
public final class BLEPeripheral: NSObject
{
    private enum NotificationKind {
        case message
        case acknowledgment
    }

    private struct NotificationItem {
        let messageID: UUID
        let data: Data
        let kind: NotificationKind
        let chunkIndex: Int?
        let totalChunks: Int?

        init(
            messageID: UUID,
            data: Data,
            kind: NotificationKind,
            chunkIndex: Int? = nil,
            totalChunks: Int? = nil
        ) {
            self.messageID = messageID
            self.data = data
            self.kind = kind
            self.chunkIndex = chunkIndex
            self.totalChunks = totalChunks
        }
    }
    
    /// メッセージの送信進捗通知
    var onSendProgress: ((
        _ messageID: UUID,
        _ deviceID: UUID,
        _ sentChunks: Int,
        _ totalChunks: Int
    ) -> Void)?
    
#if DEBUG
private var debugAcknowledgmentEnabled = true
#endif
    
    private(set) var messageAssembler = BLEMessageAssembler()

    func shareCompletedHistory(_ history: BLECompletedMessageHistory) {
        messageAssembler = BLEMessageAssembler(completedHistory: history)
    }
    var sendLedger = BLESendLedger()
    private var peripheralManager: CBPeripheralManager!
    private var messageCharacteristic: CBMutableCharacteristic?
    private var notificationQueues: [UUID: BLEPacketBuffer<NotificationItem>] = [:]
    private var controlScheduler = BLEControlPacketScheduler()
    // CentralごとのACK待機中messageID
    private var pendingOutgoingAcknowledgments: [UUID: Set<UUID>] = [:]
    // ACK未着時の再送用パケットを保持
    // Central ID → Message ID → 分割パケット
    private var outgoingRetryPackets: [UUID: [UUID: [NotificationItem]]] = [:]
    // Central・messageIDごとの再送回数
    private var outgoingRetryCounts: [UUID: [UUID: Int]] = [:]
    // Central・messageIDごとのACKタイムアウトタスク
    private var outgoingAcknowledgmentTimeoutTasks: [UUID: [UUID: DispatchWorkItem]] = [:]
    private let sendLoopGate = BLESendLoopGate()
    private var outgoingACKTimerIDs: [UUID: [UUID: UUID]] = [:]
    public weak var delegate: BLEPeripheralDelegate?
    private var subscribedCentrals: [UUID: CBCentral] = [:]
    private var notificationTimeoutTasks: [UUID: DispatchWorkItem] = [:]
    private let notificationTimeout: TimeInterval = 30
    private var notificationTimeoutIDs: [UUID: UUID] = [:]
    
    // 1デバイスあたりの送信待ちデータ上限：2MB
    private let maxNotificationQueueBytes = 2_097_152

    private var serviceRegistrationInProgress = false
    private var registeringService: CBMutableService?
    private var cancelledServiceRegistrationPending = false

    private var serviceReady = false
    private var advertisingRequested = false
    private var advertisementLocalName: String?
    private var isAdvertisingStartPending = false
    private var advertisingLocalNameAtStart: String?
    private var advertisingRetryTask: Task<Void, Never>?
    private var remainingAdvertisingRetries = 3

    private var advertisingRestart = BLEAdvertisingRestart()

    private func resetAdvertisingRetry() {
        advertisingRestart.cancel()
        advertisingRetryTask?.cancel()
        advertisingRetryTask = nil
        remainingAdvertisingRetries = 3
    }

    private func retryAdvertisingIfNeeded() {
        guard advertisingRequested,
              peripheralManager.state == .poweredOn,
              advertisingRetryTask == nil,
              remainingAdvertisingRetries > 0 else { return }
        remainingAdvertisingRetries -= 1
        advertisingRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.advertisingRetryTask = nil
            guard self.advertisingRequested else { return }
            self.startAdvertising()
        }
    }

    
    public func setAdvertisementLocalName(_ name: String?) {

        guard advertisementLocalName != name else {
            return
        }

        advertisementLocalName = name

        guard !isAdvertisingStartPending,
              advertisingRequested,
              serviceReady,
              peripheralManager.state == .poweredOn
        else {
            return
        }

        if peripheralManager.isAdvertising {
            peripheralManager.stopAdvertising()
        }

        restartAdvertising()
    }

    public override init()
    {
        super.init()

        peripheralManager = CBPeripheralManager(
            delegate: self,
            queue: nil
        )
    }

    // Internal offline constructor for deterministic integration tests.
    // Do not call radio operations on this instance.
    init(offlineForTesting: Bool) {
        precondition(offlineForTesting)
        super.init()
    }

    public func startAdvertising()
    {
        advertisingRequested = true

        guard peripheralManager.state == .poweredOn
        else
        {
            return
        }

        if serviceReady
        {
            advertise()
        }
        else
        {
            setupService()
        }
    }

    public func stopAdvertising()
    {
        advertisingRequested = false
        resetAdvertisingRetry()

        guard !isAdvertisingStartPending else {
            return
        }

        advertisingLocalNameAtStart = nil

        peripheralManager.stopAdvertising()
    }

    private func setupService()
    {
        guard peripheralManager.state == .poweredOn,
              !serviceReady,
              !serviceRegistrationInProgress
        else {
            return
        }

        serviceRegistrationInProgress = true

        // The manager owns one service. Clear any registration retained across a radio restart.
        peripheralManager.removeAllServices()

        let characteristic = CBMutableCharacteristic(
            type: BLEUUID.message,
            properties: [.write, .notify],
            value: nil,
            permissions: [.writeable]
        )

        let service = CBMutableService(
            type: BLEUUID.service,
            primary: true
        )

        service.characteristics = [characteristic]
        registeringService = service

        messageCharacteristic = characteristic
        serviceReady = false

#if DEBUG
        print("[BLEPeripheral] Registering service:", service.uuid)
#endif
        peripheralManager.add(service)
    }

    private func restartAdvertising() {
        let token = advertisingRestart.begin()
        advertise(restart: token)
    }

    private func advertise(restart: UUID? = nil)
    {
        guard advertisingRequested,
              serviceReady,
              peripheralManager.state == .poweredOn,
              !isAdvertisingStartPending
        else {
            return
        }

        if let restart {
            switch advertisingRestart.poll(restart, advertising: peripheralManager.isAdvertising,
                                           nameChanged: advertisingLocalNameAtStart != advertisementLocalName) {
            case .ignore: return
            case .wait:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.advertise(restart: restart)
                }
                return
            case .timeout:
                let error = NSError(domain: "BLEChatKit", code: 1015,
                                    userInfo: [NSLocalizedDescriptionKey: "Advertising restart timed out."])
                delegate?.peripheralDidFailToAdvertise(error: error)
                return
            case .start: break
            }
        } else {
            guard !peripheralManager.isAdvertising else { return }
            advertisingRestart.cancel()
        }

        var advertisementData: [String: Any] = [
            CBAdvertisementDataServiceUUIDsKey: [
                BLEUUID.service
            ]
        ]

        if let localName = advertisementLocalName,
           !localName.isEmpty {

            advertisementData[
                CBAdvertisementDataLocalNameKey
            ] = localName
        }

        advertisingLocalNameAtStart = advertisementLocalName
        isAdvertisingStartPending = true

        peripheralManager.startAdvertising(advertisementData)
    }
    
    @discardableResult
    public func send(_ message: String,
                     to centralID: UUID,
                     messageID: UUID = UUID()) throws -> Bool
    {
        guard peripheralManager.state == .poweredOn,
              messageCharacteristic != nil,
              subscribedCentrals[centralID] != nil
        else {
            return false
        }

        // 通常メッセージも分割送信処理へ統一
        try sendChunked(
            message,
            to: centralID,
            messageID: messageID
        )

        return true
    }

    public func sendChunked(_ message: String,
                            to centralID: UUID,
                            messageID: UUID = UUID()) throws
    {
        guard let central = subscribedCentrals[centralID],
              let characteristic = messageCharacteristic
        else {
            throw BLETransportError.invalidMessage
        }

        let maximumLength = central.maximumUpdateValueLength

        // ★ ここを変更
        let chunkSize = min(maximumLength - BLEMessagePacket.headerSize,
                            Int(UInt16.max))

        guard chunkSize > 0
        else
        {
            throw BLETransportError.messageTooLarge
        }

        let callerID = messageID
        let packets = try BLEMessagePacketBuilder.build(
            message: message,
            chunkSize: chunkSize,
            messageID: callerID
        )
        
        try enqueueMessagePackets(packets, callerID: callerID, to: centralID,
                                  maximumLength: maximumLength)
        sendNextNotification(to: centralID, characteristic: characteristic)
    }

    // Shared production queue admission; no radio call in this boundary.
    func enqueueMessagePackets(_ packets: [BLEMessagePacket], callerID: UUID,
                               to centralID: UUID, maximumLength: Int) throws {
        guard let messageID = packets.first?.messageID else {
            throw BLETransportError.invalidMessage
        }

#if DEBUG
        print(
            "[BLEPeripheral] Sending messageID:",
            messageID
        )
#endif

        let encodedPackets = try packets.enumerated().map { index, packet in

            NotificationItem(
                messageID: packet.messageID,
                data: try packet.encode(),
                kind: .message,
                chunkIndex: index,
                totalChunks: packets.count
            )
        }

        guard encodedPackets.allSatisfy({
            $0.data.count <= maximumLength
        }) else {
            throw BLETransportError.messageTooLarge
        }

        // 現在の送信待ちデータサイズ
        let currentSize = notificationQueueSize(for: centralID)

        // 今回追加するパケットの合計サイズ
        let additionalSize = encodedPackets.reduce(0) {
            $0 + $1.data.count
        }

        // 送信キューの上限を確認
        guard additionalSize <= maxNotificationQueueBytes,
              currentSize <= maxNotificationQueueBytes - additionalSize
        else
        {
            throw BLETransportError.messageTooLarge
        }

        try sendLedger.reserve(message: callerID, wire: messageID, peer: centralID, bytes: additionalSize)

        // ACK未着時の再送用パケットを保存
        outgoingRetryPackets[centralID,
                             default: [:]][messageID] = encodedPackets
        
        // 初回送信なので再送回数は0
        outgoingRetryCounts[
            centralID,
            default: [:]
        ][messageID] = 0


#if DEBUG
        print("[BLEPeripheral] Retry packets saved:",
              messageID,
              "count:",
              encodedPackets.count)
#endif
        
        // ACK待機対象として登録
        pendingOutgoingAcknowledgments[
            centralID,
            default: []
        ].insert(messageID)

#if DEBUG
        print(
            "[BLEPeripheral] Waiting for ACK:",
            messageID,
            "from:",
            centralID
        )
#endif

        // 上限以内ならキューに追加
        notificationQueues[centralID, default: []].append(
            contentsOf: encodedPackets
        )

    }

    private func sendNextNotification(to centralID: UUID,
                                      characteristic: CBMutableCharacteristic)
    {
#if DEBUG
        print(
               "[BLEPeripheral] sendNextNotification called:",
               centralID,
               "queue:",
               notificationQueues[centralID]?.count ?? 0
           )
#endif
        guard let central = subscribedCentrals[centralID]
        else
        {
            return
        }

        // 送信待ちパケットがなければ処理しない
        guard notificationQueues[centralID]?.isEmpty == false
        else {
            return
        }
        
        guard let loopToken = sendLoopGate.begin(peer: centralID) else { return }
        defer { sendLoopGate.end(peer: centralID, token: loopToken) }

        var didSendPacket = false
        while let index = notificationQueues[centralID].flatMap({ queue in
            controlScheduler.nextIndex(in: queue, for: centralID, isControl: { $0.kind == .acknowledgment })
        }), let item = notificationQueues[centralID]?[index] {
            guard sendLoopGate.owns(peer: centralID, token: loopToken),
                  messageCharacteristic === characteristic,
                  subscribedCentrals[centralID] != nil else { return }
            let generation = sendLedger.generation(wire: item.messageID, peer: centralID)

            let success = peripheralManager.updateValue(
                item.data,
                for: characteristic,
                onSubscribedCentrals: [central]
            )
            
            guard success else {
#if DEBUG
                print(
                    "[BLEPeripheral] Backpressure detected:",
                    centralID
                )

                print(
                    "[BLEPeripheral] Remaining packets:",
                    notificationQueues[centralID]?.count ?? 0
                )
#endif

                break
            }

            notificationQueues[centralID]?.remove(at: index)
            controlScheduler.didSend(isControl: item.kind == .acknowledgment, for: centralID)
            didSendPacket = true
            let isFinal = item.kind == .message && item.chunkIndex != nil && item.totalChunks != nil && item.chunkIndex == (item.totalChunks ?? 0) - 1
            if isFinal { sendLedger.markFinalSubmitted(wire: item.messageID, peer: centralID) }
            
            // メッセージの送信進捗を通知
            if item.kind == .message,
               let chunkIndex = item.chunkIndex,
               let totalChunks = item.totalChunks,
               pendingOutgoingAcknowledgments[centralID]?
                   .contains(item.messageID) == true,
                let callerID = sendLedger.callerID(wire: item.messageID, peer: centralID) {
                onSendProgress?(
                    callerID,
                    centralID,
                    chunkIndex + 1,
                    totalChunks
                )
            }

            guard sendLoopGate.owns(peer: centralID, token: loopToken),
                  messageCharacteristic === characteristic, subscribedCentrals[centralID] != nil else { return }
            if isFinal, let generation,
               sendLedger.generation(wire: item.messageID, peer: centralID) == generation,
               let callerID = sendLedger.callerID(wire: item.messageID, peer: centralID) {

#if DEBUG
                print(
                    "[BLEPeripheral] Message enqueue completed:",
                    item.messageID
                )
#endif
                
                startOutgoingAcknowledgmentTimeout(
                    messageID: item.messageID,
                    for: centralID
                )

                delegate?.peripheralDidFinishEnqueuing(
                    messageID: callerID,
                    to: centralID
                )
            }
            guard sendLoopGate.owns(peer: centralID, token: loopToken),
                  messageCharacteristic === characteristic, subscribedCentrals[centralID] != nil else { return }

            if notificationQueues[centralID]?.isEmpty == true {
                notificationQueues.removeValue(forKey: centralID)
                controlScheduler.clear(for: centralID)
            }
        }

        if notificationQueues[centralID]?.isEmpty != false {

            cancelNotificationTimeout(for: centralID)

#if DEBUG
            print(
                "[BLEPeripheral] Notification queue drained:",
                centralID
            )
#endif

            sendLoopGate.notifyDrained(
                peer: centralID, token: loopToken,
                notify: { self.delegate?.peripheralDidFinishEnqueuing(to: centralID) },
                hasPending: {
                    self.notificationQueues[centralID]?.isEmpty == false &&
                    self.messageCharacteristic === characteristic &&
                    self.subscribedCentrals[centralID] != nil
                },
                resume: {
                    // Arm the watchdog before deferring. Avoid recursive delegate drains.
                    self.startNotificationTimeout(for: centralID)
                    Task { @MainActor [weak self] in
                        guard let self, let current = self.messageCharacteristic else { return }
                        self.sendNextNotification(to: centralID, characteristic: current)
                    }
                }
            )
        }
        else if didSendPacket ||
                notificationTimeoutTasks[centralID] == nil
        {

            startNotificationTimeout(for: centralID)
        }
    }
    
    // Actual ACK cleanup and terminal callback, also used by offline tests.
    func handleAcknowledgment(messageID: UUID, from centralID: UUID) {
        // 送信待ちのmessageIDと照合
        if var pending = pendingOutgoingAcknowledgments[centralID],
           sendLedger.canAcceptACK(wire: messageID, peer: centralID),
           pending.remove(messageID) != nil {

            // ACK待機状態を更新
            if pending.isEmpty {
                pendingOutgoingAcknowledgments.removeValue(
                    forKey: centralID
                )
            } else {
                pendingOutgoingAcknowledgments[centralID] = pending
            }

#if DEBUG
            print(
                "[BLEPeripheral] ACK matched:",
                messageID,
                "from:",
                centralID
            )
#endif
            
            // ACK受信済みメッセージの再送データを削除
            if var retryPackets = outgoingRetryPackets[centralID] {

                retryPackets.removeValue(forKey: messageID)

                if retryPackets.isEmpty {
                    outgoingRetryPackets.removeValue(
                        forKey: centralID
                    )
                } else {
                    outgoingRetryPackets[centralID] = retryPackets
                }
            }
            
            // ACK受信済みメッセージの再送回数を削除
            if var retryCounts = outgoingRetryCounts[centralID] {

                retryCounts.removeValue(forKey: messageID)

                if retryCounts.isEmpty {
                    outgoingRetryCounts.removeValue(
                        forKey: centralID
                    )
                } else {
                    outgoingRetryCounts[centralID] = retryCounts
                }
            }
            
            cancelOutgoingAcknowledgmentTimeout(
                messageID: messageID,
                for: centralID
            )

            notificationQueues[centralID]?.removeAll {
                $0.kind == .message && $0.messageID == messageID
            }
            if notificationQueues[centralID]?.isEmpty == true {
                notificationQueues.removeValue(forKey: centralID)
                controlScheduler.clear(for: centralID)
                cancelNotificationTimeout(for: centralID)
            }
            if let callerID = sendLedger.finish(wire: messageID, peer: centralID) {
                delegate?.peripheralDidReceiveAcknowledgment(
                    messageID: callerID, from: centralID
                )
            }
        } else {

#if DEBUG
            print(
                "[BLEPeripheral] Unknown ACK:",
                messageID,
                "from:",
                centralID
            )
#endif
        }

    }

    private func handleReceivedPacket(_ data: Data,
                                      from central: CBCentral)
    {
        do
        {
            let packet = try BLEMessagePacket.decode(
                from: data
            )

            guard let restoredData = messageAssembler.append(
                packet,
                from: central.identifier
            )
            else
            {
                // まだ全チャンクが揃っていない
                return
            }

            let message = try BLETransport.decode(
                restoredData
            )

            delegate?.peripheralDidReceiveMessage(
                message,
                from: central.identifier
            )

        }
        catch
        {
#if DEBUG
            print("BLE packet decode failed: \(error)")
#else
            print("BLE packet decode failed")
#endif
        }
    }
    
    
    private func cleanupAllConnections(beforeFailures: () -> Void = {})
    {
        // 失敗通知対象のメッセージをまとめる
        var pendingMessages: [UUID: Set<UUID>] = [:]

        // Notificationキュー内の未送信メッセージ
        for (centralID, items) in notificationQueues {

            let messageIDs = Set(
                items
                    .filter { $0.kind == .message }
                    .map { $0.messageID }
            )

            pendingMessages[
                centralID,
                default: []
            ].formUnion(messageIDs)
        }

        // ACK待機中のメッセージも失敗対象に追加
        for (centralID, messageIDs) in pendingOutgoingAcknowledgments {

            pendingMessages[
                centralID,
                default: []
            ].formUnion(messageIDs)
        }

        // ACK待機状態をすべて削除
        pendingOutgoingAcknowledgments.removeAll()
        
        // 再送用パケットをすべて削除
        outgoingRetryPackets.removeAll()
        
        // 再送回数をすべて削除
        outgoingRetryCounts.removeAll()

        // 送信キューをすべて削除
        notificationQueues.removeAll()
        controlScheduler.clearAll()

        // タイムアウト監視をすべて解除
        for task in notificationTimeoutTasks.values
        {
            task.cancel()
        }

        notificationTimeoutTasks.removeAll()
        notificationTimeoutIDs.removeAll()
        
        // ACKタイムアウト監視をすべて解除
        for tasks in outgoingAcknowledgmentTimeoutTasks.values {
            for task in tasks.values {
                task.cancel()
            }
        }

        // ACKタイマー管理情報を初期化
        outgoingAcknowledgmentTimeoutTasks.removeAll()
        outgoingACKTimerIDs.removeAll()


        // 送信中フラグをすべて解除
        sendLoopGate.invalidateAll()

        // 受信状態を初期化
        messageAssembler.resetAllPendingMessages()

        // 購読デバイスをすべて削除
        subscribedCentrals.removeAll()

        // 内部状態を初期化した後で失敗通知
        let failed = pendingMessages.flatMap { centralID, ids in
            ids.compactMap { sendLedger.prepareFailure(wire: $0, peer: centralID) }
        }
        sendLedger.deliverFailures(failed, afterStateUpdate: beforeFailures) { failure in
            delegate?.peripheralDidFailToSend(
                messageID: failure.messageID, to: failure.peer,
                error: BLESendError.disconnected
            )
        }

#if DEBUG
        print("BLE peripheral connections cleaned up")
#endif
    }
    
    private func notificationQueueSize(for centralID: UUID) -> Int
    {
        notificationQueues[centralID]?.reduce(0) {
            $0 + ($1.kind == .message ? $1.data.count : 0)
        } ?? 0
    }
    
    private func cancelNotificationTimeout(for centralID: UUID)
    {
        notificationTimeoutTasks[centralID]?.cancel()
        notificationTimeoutTasks.removeValue(forKey: centralID)
        notificationTimeoutIDs.removeValue(forKey: centralID)
    }
    
    private func startNotificationTimeout(for centralID: UUID)
    {
#if DEBUG
        print(
                "[BLEPeripheral] Starting notification timeout:",
                centralID
            )
#endif
        cancelNotificationTimeout(for: centralID)

        let timeoutID = UUID()

        notificationTimeoutIDs[centralID] = timeoutID

        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }

            guard self.notificationTimeoutIDs[centralID] == timeoutID else {
                return
            }
            
            // 未送信パケットが残っているか確認
            guard self.notificationQueues[centralID]?.isEmpty == false
            else {
                self.cancelNotificationTimeout(for: centralID)
                return
            }

#if DEBUG
            print("BLE notification timeout:", centralID)
#else
            print("BLE notification timeout")
#endif

            let failedItems = self.notificationQueues.removeValue(
                forKey: centralID
            ) ?? []

            self.controlScheduler.clear(for: centralID)
            self.cancelNotificationTimeout(for: centralID)
            self.sendLoopGate.invalidate(peer: centralID)

            let messageIDs = Set(
                failedItems
                    .filter { $0.kind == .message }
                    .map { $0.messageID }
            )
            
            // 送信失敗したメッセージをACK待機対象から削除
            if var pending = self.pendingOutgoingAcknowledgments[centralID] {

                pending.subtract(messageIDs)

                if pending.isEmpty {
                    self.pendingOutgoingAcknowledgments.removeValue(
                        forKey: centralID
                    )
                } else {
                    self.pendingOutgoingAcknowledgments[centralID] = pending
                }
            }
            
            // Notification送信失敗したメッセージの再送データを削除
            if var retryPackets = self.outgoingRetryPackets[centralID] {

                for messageID in messageIDs {
                    retryPackets.removeValue(forKey: messageID)
                }

                if retryPackets.isEmpty {
                    self.outgoingRetryPackets.removeValue(
                        forKey: centralID
                    )
                } else {
                    self.outgoingRetryPackets[centralID] = retryPackets
                }
            }
            
            // Notification送信失敗したメッセージの再送回数を削除
            if var retryCounts = self.outgoingRetryCounts[centralID] {

                for messageID in messageIDs {
                    retryCounts.removeValue(forKey: messageID)
                }

                if retryCounts.isEmpty {
                    self.outgoingRetryCounts.removeValue(
                        forKey: centralID
                    )
                } else {
                    self.outgoingRetryCounts[centralID] = retryCounts
                }
            }


            for wireID in messageIDs { self.cancelOutgoingAcknowledgmentTimeout(messageID: wireID, for: centralID) }
            let failed = messageIDs.compactMap { self.sendLedger.prepareFailure(wire: $0, peer: centralID) }
            self.sendLedger.deliverFailures(failed) { failure in
                self.delegate?.peripheralDidFailToSend(
                    messageID: failure.messageID,
                    to: failure.peer,
                    error: BLESendError.notificationTimeout
                )
            }
        }

        notificationTimeoutTasks[centralID] = task

        DispatchQueue.main.asyncAfter(
            deadline: .now() + notificationTimeout,
            execute: task
        )
    }
    
    private func enqueueOutgoingRetry(messageID: UUID,
                                      for centralID: UUID) -> Bool
    {
        // ACK待機中で、再送可能な接続か確認
        guard pendingOutgoingAcknowledgments[centralID]?
            .contains(messageID) == true,
              subscribedCentrals[centralID] != nil,
              let characteristic = messageCharacteristic,
              let packets = outgoingRetryPackets[centralID]?[messageID],
              !packets.isEmpty
        else {
            return false
        }

        // 同じメッセージが既にキューにないか確認
        let alreadyQueued = notificationQueues[centralID]?
            .contains(where: {
                $0.messageID == messageID && $0.kind == .message
            }) ?? false

        guard !alreadyQueued else {
            return false
        }

        // 再送パケットの合計サイズ
        let additionalSize = packets.reduce(0) {
            $0 + $1.data.count
        }

        let currentSize = notificationQueueSize(for: centralID)

        // Notificationキューの上限を確認
        guard additionalSize <= maxNotificationQueueBytes,
              currentSize <= maxNotificationQueueBytes - additionalSize
        else {
            return false
        }

        // 保存済みパケットを再送キューへ追加
        notificationQueues[centralID, default: []].append(
            contentsOf: packets
        )

#if DEBUG
        print(
            "[BLEPeripheral] Retry enqueued:",
            messageID,
            "packets:",
            packets.count
        )
#endif

        // 再送開始
        sendNextNotification(
            to: centralID,
            characteristic: characteristic
        )

        return true
    }

    
#if DEBUG
public func debugSetAcknowledgmentEnabled(_ enabled: Bool) {
    debugAcknowledgmentEnabled = enabled

    print(
        "[BLEPeripheral] DEBUG ACK enabled:",
        enabled
    )
}
#endif
    
    func sendAcknowledgment(messageID: UUID,
                            to centralID: UUID) throws
    {
#if DEBUG
guard debugAcknowledgmentEnabled else {
    print("[BLEPeripheral] DEBUG ACK suppressed:", messageID)
    return
}
#endif
        guard let central = subscribedCentrals[centralID],
              let characteristic = messageCharacteristic
        else {
            throw BLETransportError.invalidMessage
        }

        guard try enqueueAcknowledgment(messageID: messageID, to: centralID,
                                         maximumLength: central.maximumUpdateValueLength) else { return }
        sendNextNotification(to: centralID, characteristic: characteristic)
    }

    func enqueueAcknowledgment(messageID: UUID, to centralID: UUID, maximumLength: Int) throws -> Bool {
        let packet = BLEAcknowledgmentPacket(
            messageID: messageID
        )

        let data = packet.encode()

        guard data.count <= maximumLength else {
            throw BLETransportError.messageTooLarge
        }

        // ACK budget is independent of the data queue budget.
        let controls = (notificationQueues[centralID] ?? []).filter { $0.kind == .acknowledgment }
        if controls.contains(where: { $0.messageID == messageID }) { return false }
        guard controls.count < 128,
              notificationQueues.values.reduce(0, { $0 + $1.filter { $0.kind == .acknowledgment }.count }) < 512 else {
            throw BLESendError.queueFull
        }
        let item = NotificationItem(
            messageID: messageID,
            data: data,
            kind: .acknowledgment
        )

        notificationQueues[centralID, default: []].append(item)
        controlScheduler.didEnqueue(controls: 1, for: centralID)
        return true
    }

    private func cancelOutgoingAcknowledgmentTimeout(
        messageID: UUID,
        for centralID: UUID
    ) {
        outgoingACKTimerIDs[centralID]?.removeValue(forKey: messageID)
        if outgoingACKTimerIDs[centralID]?.isEmpty == true { outgoingACKTimerIDs.removeValue(forKey: centralID) }
        guard var tasks = outgoingAcknowledgmentTimeoutTasks[centralID]
        else {
            return
        }

        // 対象メッセージのタイマーを解除
        tasks.removeValue(forKey: messageID)?.cancel()

        // 残りのタイマーを管理
        if tasks.isEmpty {
            outgoingAcknowledgmentTimeoutTasks.removeValue(
                forKey: centralID
            )
        } else {
            outgoingAcknowledgmentTimeoutTasks[centralID] = tasks
        }
    }
    
    
    private func startOutgoingAcknowledgmentTimeout(
        messageID: UUID,
        for centralID: UUID
    ) {
        guard pendingOutgoingAcknowledgments[centralID]?
            .contains(messageID) == true
        else {
            return
        }

        // 既存タイマーがあれば解除
        cancelOutgoingAcknowledgmentTimeout(
            messageID: messageID,
            for: centralID
        )

        guard let generation = sendLedger.generation(wire: messageID, peer: centralID) else { return }
        let timerID = UUID()
        outgoingACKTimerIDs[centralID, default: [:]][messageID] = timerID
        let task = DispatchWorkItem { [weak self] in
            guard let self,
                  self.outgoingACKTimerIDs[centralID]?[messageID] == timerID,
                  self.sendLedger.generation(wire: messageID, peer: centralID) == generation else { return }

            // まだACK待機中か確認
            guard self.pendingOutgoingAcknowledgments[centralID]?
                .contains(messageID) == true
            else {
                return
            }

#if DEBUG
            print(
                "[BLEPeripheral] ACK timeout:",
                messageID,
                "from:",
                centralID
            )
#endif

            self.cancelOutgoingAcknowledgmentTimeout(
                messageID: messageID,
                for: centralID
            )
            
            // 再送可能なら同じmessageIDで再送する
            if let attempt = self.nextOutgoingRetryAttempt(
                messageID: messageID,
                for: centralID
            ) {
                if self.enqueueOutgoingRetry(
                    messageID: messageID,
                    for: centralID
                ) {
#if DEBUG
                    print(
                        "[BLEPeripheral] ACK retry:",
                        messageID,
                        "attempt:",
                        attempt
                    )
#endif

                    // 再送を開始できたので失敗通知しない
                    return
                }

#if DEBUG
                print(
                    "[BLEPeripheral] ACK retry enqueue failed:",
                    messageID
                )
#else
                print("[BLEPeripheral] ACK retry enqueue failed")
#endif
            }
            
            // 送信失敗が確定したため再送用データを削除
            self.outgoingRetryPackets[centralID]?
                .removeValue(forKey: messageID)

            if self.outgoingRetryPackets[centralID]?.isEmpty == true {
                self.outgoingRetryPackets.removeValue(forKey: centralID)
            }

            // 再送回数も削除
            self.outgoingRetryCounts[centralID]?
                .removeValue(forKey: messageID)

            if self.outgoingRetryCounts[centralID]?.isEmpty == true {
                self.outgoingRetryCounts.removeValue(forKey: centralID)
            }


            // ACK待機情報から対象メッセージを削除
            if var pending = self.pendingOutgoingAcknowledgments[centralID],
               pending.remove(messageID) != nil {

                if pending.isEmpty {
                    self.pendingOutgoingAcknowledgments.removeValue(
                        forKey: centralID
                    )
                } else {
                    self.pendingOutgoingAcknowledgments[centralID] = pending
                }

                // ACKタイムアウトによる送信失敗を通知
                if let callerID = self.sendLedger.finish(wire: messageID, peer: centralID) {
                    self.delegate?.peripheralDidFailToSend(
                        messageID: callerID, to: centralID, error: BLESendError.acknowledgmentTimeout
                    )
                }
            }
        }

        outgoingAcknowledgmentTimeoutTasks[
            centralID,
            default: [:]
        ][messageID] = task

        DispatchQueue.main.asyncAfter(
            deadline: .now() + BLEAcknowledgmentPolicy.peripheralWait,
            execute: task
        )
    }

    
    public func stopAndRemoveServices() {

        // Advertisingの自動再開を抑制
        advertisingRequested = false
        resetAdvertisingRetry()
        
        // サービス登録中に停止したことを記録
        cancelledServiceRegistrationPending =
            serviceRegistrationInProgress

        // Advertising停止 (offline integration tests have no native radio)
        peripheralManager?.stopAdvertising()

        // GATTサービス削除
        if peripheralManager?.state == .poweredOn {
            peripheralManager.removeAllServices()

#if DEBUG
            print("[BLEPeripheral] GATT service removal requested")
#endif
        }

        // サービス登録状態を初期化
        serviceReady = false
        messageCharacteristic = nil

        // 通信状態を初期化
        cleanupAllConnections()

#if DEBUG
        print("[BLEPeripheral] Stop and cleanup requested")
#endif
    }
    
    
    private func nextOutgoingRetryAttempt(messageID: UUID,
                                          for centralID: UUID) -> Int?
    {
        // 再送データと現在の再送回数を確認
        guard outgoingRetryPackets[centralID]?[messageID] != nil,
              let currentCount = outgoingRetryCounts[centralID]?[messageID],
              currentCount < BLEAcknowledgmentPolicy.retryLimit
        else {
            return nil
        }

        // 再送回数を1回増やす
        let nextCount = currentCount + 1

        outgoingRetryCounts[
            centralID,
            default: [:]
        ][messageID] = nextCount

        return nextCount
    }


}

// MARK: - CBPeripheralManagerDelegate

extension BLEPeripheral: @preconcurrency CBPeripheralManagerDelegate
{
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager)
    {
        let state: BLEPeripheralState

        switch peripheral.state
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

        if peripheral.state == .poweredOn
        {
            if advertisingRequested
            {
                if serviceReady
                {
                    advertise()
                } else {
                    setupService()
                }
            }
        }
        else
        {
            resetAdvertisingRetry()
            serviceReady = false
            serviceRegistrationInProgress = false
            registeringService = nil
            cancelledServiceRegistrationPending = false
            messageCharacteristic = nil
            isAdvertisingStartPending = false
            advertisingLocalNameAtStart = nil

            // Bluetoothが使用できない場合は通信状態を破棄
            cleanupAllConnections {
                self.delegate?.peripheralDidUpdateState(state)
            }
            return
        }

        delegate?.peripheralDidUpdateState(state)
    }
    
    public func peripheralManagerIsReady(toUpdateSubscribers
                                         peripheral: CBPeripheralManager)
    {
        guard let characteristic = messageCharacteristic
        else
        {
            return
        }
        
        // 未送信パケットが残っているCentralへ送信再開
        for centralID in Array(notificationQueues.keys) {

#if DEBUG
            print(
                "[BLEPeripheral] Resuming notifications:",
                centralID,
                "remaining:",
                notificationQueues[centralID]?.count ?? 0
            )
#endif

            sendNextNotification(
                to: centralID,
                characteristic: characteristic
            )
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  didReceiveWrite requests: [CBATTRequest])
    {
        for request in requests
        {
            
            guard serviceReady, request.characteristic === messageCharacteristic,
                  request.offset == 0,
                  let data = request.value
            else {
                peripheral.respond(
                    to: request,
                    withResult: .invalidPdu
                )
                continue
            }
            do
            {
                
                if BLEAcknowledgmentPacket.isPacket(data) {

                    let ack = try BLEAcknowledgmentPacket.decode(
                        from: data
                    )

                    let centralID = request.central.identifier

                    handleAcknowledgment(messageID: ack.messageID, from: centralID)

                    peripheral.respond(
                        to: request,
                        withResult: .success
                    )

                    continue
                }


                // 分割パケットかどうか判定
                if BLEMessagePacket.isPacket(data)
                {
                    // 分割パケットをデコード
                    let packet = try BLEMessagePacket.decode(from: data)
                    
                    if let duplicate = messageAssembler.duplicateDisposition(packet, from: request.central.identifier) {
                        if duplicate == .acknowledge {
#if DEBUG
                            print("[BLEPeripheral] Duplicate message, re-ACK:", packet.messageID)
#endif
                            do {
                                try sendAcknowledgment(
                                    messageID: packet.messageID,
                                    to: request.central.identifier
                                )
                            } catch {
#if DEBUG
                                print(
                                    "[BLEPeripheral] Duplicate ACK enqueue failed:",
                                    error
                                )
#else
                                print("[BLEPeripheral] Duplicate ACK enqueue failed")
#endif
                            }
                        }

                        peripheral.respond(
                            to: request,
                            withResult: .success
                        )
                        continue
                    }
                    
                    if let restoredData = messageAssembler.append(
                        packet,
                        from: request.central.identifier
                    ) {
                        let message = try BLETransport.decode(
                            restoredData
                        )

                        messageAssembler.markMessageCompleted(
                            messageID: packet.messageID,
                            from: request.central.identifier
                        )

                        delegate?.peripheralDidReceiveMessage(
                            message,
                            from: request.central.identifier
                        )

                        // 受信完了ACKを送信
                        do {
                            try sendAcknowledgment(
                                messageID: packet.messageID,
                                to: request.central.identifier
                            )
                        } catch {
#if DEBUG
                            print("[BLEPeripheral] ACK enqueue failed:", error)
#else
                            print("[BLEPeripheral] ACK enqueue failed")
#endif
                        }
                    }
                }
                else
                {
                    // 従来の通常メッセージ
                    let message = try BLETransport.decode(data)
                    
                    delegate?.peripheralDidReceiveMessage(
                        message,
                        from: request.central.identifier
                    )
                }
                
                peripheral.respond(to: request,
                                   withResult: .success)
            }
            catch
            {
#if DEBUG
                print("BLE receive error: \(error)")
#else
                print("BLE receive error")
#endif
                
                peripheral.respond(
                    to: request,
                    withResult: .unlikelyError
                )
            }
        }
    }
    
    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  didAdd service: CBService,
                                  error: Error?)
    {
        guard serviceRegistrationInProgress, registeringService === service else {
            return
        }
        registeringService = nil

        if cancelledServiceRegistrationPending {

            // 停止前のサービス登録完了通知を処理
            cancelledServiceRegistrationPending = false
            serviceRegistrationInProgress = false

            serviceReady = false
            messageCharacteristic = nil

            // 遅れて登録されたサービスも削除
            if peripheralManager.state == .poweredOn {
                peripheralManager.removeAllServices()
            }

#if DEBUG
            print(
                "[BLEPeripheral] Cancelled service registration callback handled"
            )
#endif

            // 停止後に再起動要求があった場合は再登録
            if advertisingRequested,
               peripheralManager.state == .poweredOn {

                setupService()
            }

            return
        }


        serviceRegistrationInProgress = false

        if let error {
            serviceReady = false

            delegate?.peripheralDidFailToAdvertise(
                error: error
            )
            retryAdvertisingIfNeeded()
            return
        }

        serviceReady = true
#if DEBUG
        print("[BLEPeripheral] Service registered:", service.uuid)
#endif

        if advertisingRequested {
            advertise()
        }
    }

    public func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager,
        error: Error?
    ) {
        isAdvertisingStartPending = false

        guard advertisingRequested,
              serviceReady,
              peripheral.state == .poweredOn
        else {
            if peripheral.state == .poweredOn,
               peripheral.isAdvertising {
                peripheral.stopAdvertising()
            }
            return
        }

        if let error {
            delegate?.peripheralDidFailToAdvertise(
                error: error
            )
            retryAdvertisingIfNeeded()
            return
        }

        if advertisingLocalNameAtStart != advertisementLocalName {
            peripheral.stopAdvertising()
            restartAdvertising()
            return
        }

        resetAdvertisingRetry()
        delegate?.peripheralDidStartAdvertising()
    }
    
    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  central: CBCentral,
                                  didSubscribeTo characteristic: CBCharacteristic)
    {
        guard serviceReady, characteristic === messageCharacteristic
        else
        {
            return
        }

        let centralID = central.identifier

        // 先に購読デバイスを登録
        subscribedCentrals[centralID] = central
        
#if DEBUG
        print("[BLEPeripheral] Notification subscribed:", centralID)
#endif

        // 登録完了後にアプリ側へ通知
        delegate?.peripheralDidSubscribe(centralID: centralID)
    }
    
    
    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  central: CBCentral,
                                  didUnsubscribeFrom characteristic: CBCharacteristic)
    {
        guard serviceReady, characteristic === messageCharacteristic
        else
        {
            return
        }

        handleUnsubscribe(centralID: central.identifier)
    }

    // Actual unsubscribe cleanup; native callback validates the characteristic first.
    func handleUnsubscribe(centralID: UUID) {
        // 購読デバイスを削除
        subscribedCentrals.removeValue(forKey: centralID)

        // 未送信キューを取得して破棄
        let pendingItems = notificationQueues.removeValue(
            forKey: centralID
        ) ?? []
        controlScheduler.clear(for: centralID)
        // ACK待機中のメッセージIDを取得して削除
        let awaitingAckMessageIDs =
            pendingOutgoingAcknowledgments.removeValue(
                forKey: centralID
            ) ?? []

        // 未送信メッセージIDを取得
        let queuedMessageIDs = Set(
            pendingItems
                .filter { $0.kind == .message }
                .map { $0.messageID }
        )

        // 未送信とACK待機中のIDを統合
        let pendingMessageIDs =
            queuedMessageIDs.union(awaitingAckMessageIDs)
        
        // 購読解除したCentralの再送用パケットを削除
        outgoingRetryPackets.removeValue(forKey: centralID)
#if DEBUG
        print(
            "[BLEPeripheral] Unsubscribed pending messages:",
            pendingMessageIDs.count
        )
#endif
        
        // 購読解除したCentralの再送回数を削除
        outgoingRetryCounts.removeValue(forKey: centralID)

        // タイムアウト監視を解除
        cancelNotificationTimeout(for: centralID)
        
        // このCentralのACKタイムアウトをすべて解除
        outgoingACKTimerIDs.removeValue(forKey: centralID)
        if let tasks = outgoingAcknowledgmentTimeoutTasks.removeValue(
            forKey: centralID
        ) {
            for task in tasks.values {
                task.cancel()
            }
        }

        // 送信中フラグを解除
        sendLoopGate.invalidate(peer: centralID)

        messageAssembler.resetPendingMessages(for: centralID)
        
        // 内部状態の初期化後に失敗通知
        let failed = pendingMessageIDs.compactMap { sendLedger.prepareFailure(wire: $0, peer: centralID) }
        // Publish route removal before terminal callbacks can reenter.
        sendLedger.deliverFailures(failed, afterStateUpdate: {
            delegate?.peripheralDidUnsubscribe(centralID: centralID)
        }) { failure in
            delegate?.peripheralDidFailToSend(
                messageID: failure.messageID,
                to: failure.peer,
                error: BLESendError.disconnected
            )
        }

#if DEBUG
        print("[BLEPeripheral] Message assembler reset:", centralID)
#endif
        

#if DEBUG
        print("BLE central unsubscribed:", centralID)
#endif
    }
}
