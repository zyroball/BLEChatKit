//
//
//  BLEChatManager.swift
//  BLEChatKit
//
//  Created by Yuhei on 2026/11/15.
//


import Foundation

@MainActor
public final class BLEChatManager
{

    public weak var delegate: BLEChatManagerDelegate?

    private let central: BLECentral
    private let peripheral: BLEPeripheral
    private var readyCentralDeviceIDs = Set<UUID>()
    private var connectionStates: [UUID: BLEConnectionState] = [:]
    
    /// Central・Peripheralのいずれも、対応する通信ACKを受信した時点で通知する。
    public var onSendCompleted: ((_ messageID: UUID,
                                  _ deviceID: UUID) -> Void)?
    
    /// 再送上限や切断などによる送信失敗。ACK未受信でも相手に届いている場合がある。
    public var onSendFailed: ((_ messageID: UUID?,
                               _ deviceID: UUID,
                               _ error: Error) -> Void)?


    private var peripheralCentralIDs = Set<UUID>()
    
    /// 現在、通信準備が完了しているデバイスID
    public var readyDeviceIDs: Set<UUID> {
        readyCentralDeviceIDs.union(peripheralCentralIDs)
    }
    
    /// Reports fresh RSSI observations while signal observation is enabled.
    public var onSignalObserved: ((BLEDevice) -> Void)? {
        get { central.onSignalObserved }
        set { central.onSignalObserved = newValue }
    }

    /// Enables repeated advertisement observations without changing active connections.
    public func setSignalObservationEnabled(_ enabled: Bool) {
        central.setSignalObservationEnabled(enabled)
    }

    public var isScanning: Bool {
        central.isScanning
    }

    private var shouldRun = false
    private var isStopping = false
    private var restartAfterStop = false
    private var isCentralReady = false
    private var isPeripheralReady = false

    public init() {

        central = BLECentral()
        peripheral = BLEPeripheral()
        configureTransports()
    }

    // Internal integration seam; native instances are still the public default.
    init(central: BLECentral, peripheral: BLEPeripheral) {
        self.central = central
        self.peripheral = peripheral
        configureTransports()
    }

    private func configureTransports() {
        let ledger = BLESendLedger()
        central.sendLedger = ledger
        peripheral.sendLedger = ledger
        let history = BLECompletedMessageHistory()
        central.shareCompletedHistory(history)
        peripheral.shareCompletedHistory(history)

        central.delegate = self
        central.connection.delegate = self
        peripheral.delegate = self

        // Central側の送信進捗通知
        central.onSendProgress = { [weak self]
            messageID, deviceID, sentChunks, totalChunks in

            self?.delegate?.chatManagerDidUpdateSendProgress(
                messageID: messageID,
                deviceID: deviceID,
                sentChunks: sentChunks,
                totalChunks: totalChunks
            )
        }

        // Peripheral側の送信進捗通知
        peripheral.onSendProgress = { [weak self]
            messageID, deviceID, sentChunks, totalChunks in

            self?.delegate?.chatManagerDidUpdateSendProgress(
                messageID: messageID,
                deviceID: deviceID,
                sentChunks: sentChunks,
                totalChunks: totalChunks
            )
        }
    }

    public func start() {
        if isStopping { restartAfterStop = true; return }
        shouldRun = true

        if isCentralReady {
            central.startScan()
        }

        if isPeripheralReady {
            peripheral.startAdvertising()
        }
    }
    
#if DEBUG
public func debugSetAcknowledgmentEnabled(_ enabled: Bool) {
    peripheral.debugSetAcknowledgmentEnabled(enabled)
}
#endif

    /// BLEデバイスのスキャンと広告を停止する。
    ///
    /// 両経路のReadyを解除して対象ごとにNotReadyを通知し、Centralの切断と
    /// Peripheralのサービス削除を要求する。物理切断の完了は待たない。
    /// 停止処理中のstart()は後処理の終了後に実行する。
    public func stop() {
        if isStopping { restartAfterStop = false; return }
        isStopping = true
        restartAfterStop = false
        shouldRun = false

        // Clear both routes before any transport or client callback.
        let previouslyReadyDeviceIDs = readyDeviceIDs
        readyCentralDeviceIDs.removeAll()
        peripheralCentralIDs.removeAll()
        for deviceID in previouslyReadyDeviceIDs {
            delegate?.chatManagerDidBecomeNotReady(deviceID: deviceID)
        }

        central.stopScan()
        central.disconnectAllActivePeripherals()
        peripheral.stopAndRemoveServices()

#if DEBUG
        print("[BLEChatManager] Stop requested")
#endif
        let restart = restartAfterStop
        restartAfterStop = false
        isStopping = false
        if restart { start() }
    }

    public func connect(to deviceID: UUID) {
        guard !isStopping else { return }
        central.connect(to: deviceID)
    }
    
    /// 指定したデバイスが送信可能か判定する
    public func isReady(for deviceID: UUID) -> Bool
    {
        // Central側で通信準備が完了している
        if readyCentralDeviceIDs.contains(deviceID) {
            return true
        }

        // Peripheral側で通知購読されている
        if peripheralCentralIDs.contains(deviceID) {
            return true
        }

        return false
    }

    /// 指定したデバイスとのCentral側の接続を切断する。
    ///
    /// - Parameter deviceID: 切断対象のデバイスID
    ///
    /// 切断処理は非同期で行われる。
    /// 実際の状態変更はDelegateで通知される。
    public func disconnect(from deviceID: UUID) {
        central.disconnect(from: deviceID)
    }

    
    /// trueは送信受付。完了はonSendCompleted、失敗はonSendFailedで確認する。
    @discardableResult
    public func send(_ message: String,
                     to deviceID: UUID,
                     messageID: UUID = UUID()) throws -> Bool
    {
        try sendUsingReadyRoute(to: deviceID, centralSend: {
#if DEBUG
            print("[BLEChatKit] Central chunked send:", deviceID)
#endif
            try central.sendChunked(message, to: deviceID, messageID: messageID)
            return true
        }, peripheralSend: {
            try peripheral.send(message, to: deviceID, messageID: messageID)
        })
    }

    // Production route selection with testable transport boundaries.
    func sendUsingReadyRoute(to deviceID: UUID,
                             centralSend: () throws -> Bool,
                             peripheralSend: () throws -> Bool) rethrows -> Bool {
        if readyCentralDeviceIDs.contains(deviceID) {
            return try centralSend()
        }
        if peripheralCentralIDs.contains(deviceID) {
            return try peripheralSend()
        }
        return false
    }

    /// 広告名切替の停止待ちが上限に達するとchatManagerDidFailにBLEChatKit 1015を通知する。
    public func setAdvertisementLocalName(_ name: String?) {
        peripheral.setAdvertisementLocalName(name)
    }
    
    /// Peripheral側で購読中なら.connected、それ以外はCentralの状態を返す。
    /// 状態変更のDelegate通知はCentral側の遷移を示す。
    /// GATT準備中でも.connectedになり得るため、送信可否はisReady(for:)で確認する。
    public func connectionState(for deviceID: UUID) -> BLEConnectionState {

        if peripheralCentralIDs.contains(deviceID) {
            return .connected
        }

        return connectionStates[deviceID] ?? .disconnected
    }

#if DEBUG
public func debugDisableNotification(for deviceID: UUID) {
    central.debugDisableNotification(for: deviceID)
}
#endif
    
#if DEBUG
public func debugEnableNotification(for deviceID: UUID) {
    central.debugEnableNotification(for: deviceID)
}
#endif
    
}


extension BLEChatManager: BLECentralDelegate
{
    public func centralDidDisconnect(deviceID: UUID) {
        // 接続状態とReady解除は
        // connectionDidChangeState に一本化する
    }
    
    public func centralDidInvalidateService(deviceID: UUID) {

        // Central側のReady状態だけ解除
        let removed = readyCentralDeviceIDs.remove(deviceID)

        guard removed != nil else {
            return
        }

#if DEBUG
        print(
            "[BLEChatManager] Central service invalidated:",
            deviceID
        )
#endif

        // Peripheral側もReadyなら、全体のReadyは維持
        if !isReady(for: deviceID) {
            delegate?.chatManagerDidBecomeNotReady(
                deviceID: deviceID
            )
        }
    }
    
    public func centralDidFinishSending(messageID: UUID,
                                        to deviceID: UUID)
    {

#if DEBUG
        print("BLE message sent:",messageID,"to:",deviceID)
#endif

        onSendCompleted?(messageID,deviceID)
    }
    
    public func centralDidUpdateState(_ state: BLECentralState)
    {
        isCentralReady = (state == .poweredOn)

        if !isCentralReady
        {
            // 接続状態を更新する前にReadyを解除しない
            for deviceID in Array(connectionStates.keys)
            {
                guard connectionStates[deviceID] != .disconnected
                else {
                    continue
                }

                connectionDidChangeState(
                    deviceID: deviceID,
                    state: .disconnected
                )
            }

            readyCentralDeviceIDs.removeAll()
        }

        delegate?.chatManagerDidUpdateBluetoothState(state)

        if shouldRun && isCentralReady
        {
            central.startScan()
        }
    }
    
    public func centralDidFailToSend(
        messageID: UUID,
        to deviceID: UUID,
        error: Error
    ) {
        print("[BLEChatKit] Send failed")
#if DEBUG
        print("[BLEChatKit] Message ID:", messageID)
        print("[BLEChatKit] Device ID:", deviceID)
        print("[BLEChatKit] Error:", error.localizedDescription)
#endif

        onSendFailed?(messageID, deviceID, error)
    }
    
    public func centralDidDiscover(
        _ device: BLEDevice
    ) {

        delegate?.chatManagerDidDiscover(device)
    }


    public func centralDidReceiveMessage(
        _ message: String,
        from deviceID: UUID
    ) {
        delegate?.chatManagerDidReceiveMessage(
            message,
            from: deviceID
        )
    }
    
    
    public func centralDidBecomeReady(deviceID: UUID) {

        // BLEChatKit停止中はReady登録しない
        guard shouldRun else {
#if DEBUG
            print(
                "[BLEChatManager] Ignoring Central Ready while stopped:",
                deviceID
            )
#endif
            return
        }

        let wasReady = isReady(for: deviceID)

        let inserted = readyCentralDeviceIDs.insert(deviceID).inserted

#if DEBUG
        print(
            "[BLEChatManager] Central Ready:",
            deviceID,
            "inserted:",
            inserted
        )
#endif

        guard inserted && !wasReady else {
            return
        }

        delegate?.chatManagerDidBecomeReady(deviceID: deviceID)
    }

    
    public func centralDidBecomeNotReady(deviceID: UUID) {

        let removed = readyCentralDeviceIDs.remove(deviceID)

        guard removed != nil else {
            return
        }

#if DEBUG
        print(
            "[BLEChatManager] Central NotReady:",
            deviceID
        )
#endif

        // Peripheral側でもReadyならNotReadyにはしない
        guard !isReady(for: deviceID) else {
            return
        }

        delegate?.chatManagerDidBecomeNotReady(
            deviceID: deviceID
        )
    }
}


extension BLEChatManager: BLEConnectionDelegate
{
    
    public func connectionDidChangeState(deviceID: UUID,
                                         state: BLEConnectionState)
    {
        // 同じ状態なら通知しない
        guard (connectionStates[deviceID] ?? .disconnected) != state else {
            return
        }

        // 接続状態を更新
        if state == .disconnected {
            connectionStates.removeValue(forKey: deviceID)
        } else {
            connectionStates[deviceID] = state
        }

        switch state {

        case .disconnecting:
            let wasReady = isReady(for: deviceID)

            readyCentralDeviceIDs.remove(deviceID)

            if wasReady && !isReady(for: deviceID) {
                delegate?.chatManagerDidBecomeNotReady(
                    deviceID: deviceID
                )
            }

        case .disconnected:
            let wasReady = isReady(for: deviceID)

            readyCentralDeviceIDs.remove(deviceID)

            if wasReady && !isReady(for: deviceID) {
                delegate?.chatManagerDidBecomeNotReady(
                    deviceID: deviceID
                )
            }
        default:
            break
        }

        // アプリ側へ状態変更を通知
        delegate?.chatManagerDidChangeConnectionState(
            deviceID: deviceID,
            state: state
        )
    }

    public func connectionDidFail(
        deviceID: UUID,
        error: Error?
    ) {
        // 接続失敗したデバイスを送信可能一覧から削除
        readyCentralDeviceIDs.remove(deviceID)

        if let error {
            delegate?.chatManagerDidFail(error)
        }
    }
}


extension BLEChatManager: BLEPeripheralDelegate
{
    public func peripheralDidUpdateState(_ state: BLEPeripheralState)
    {

        isPeripheralReady = (state == .poweredOn)

        if !isPeripheralReady
        {
            // Bluetooth停止前のReady状態を保持
            let readyDeviceIDs = peripheralCentralIDs.filter {
                isReady(for: $0)
            }

            // Peripheral側の購読デバイス情報をクリア
            peripheralCentralIDs.removeAll()

            // Central側もReadyでなければNotReadyを通知
            for deviceID in readyDeviceIDs
            {
                guard !isReady(for: deviceID) else {
                    continue
                }

                delegate?.chatManagerDidBecomeNotReady(
                    deviceID: deviceID
                )
            }
        }

        if shouldRun && isPeripheralReady
        {
            peripheral.startAdvertising()
        }
    }

    
    public func peripheralDidFailToSend(to centralID: UUID,
                                 error: Error)
    {
#if DEBUG
        print("BLE peripheral send failed:", centralID, error)
#else
        print("BLE peripheral send failed")
#endif

           onSendFailed?(nil, centralID, error)
    }
    
    public func peripheralDidSubscribe(centralID: UUID)
    {
        guard shouldRun else {
#if DEBUG
            print(
                "[BLEChatManager] Ignoring subscribe while stopped:",
                centralID
            )
#endif
            return
        }

        let wasReady = isReady(for: centralID)

        let inserted = peripheralCentralIDs.insert(centralID).inserted

        guard inserted else {
            return
        }

#if DEBUG
        print(
            "[BLEChatManager] Peripheral Ready:",
            centralID
        )
#endif

        guard !wasReady else {
            return
        }

        delegate?.chatManagerDidBecomeReady(
            deviceID: centralID
        )
    }

    public func peripheralDidUnsubscribe(centralID: UUID) {

#if DEBUG
        print("[BLEChatManager] Unsubscribe callback:", centralID)
#endif

        let removed = peripheralCentralIDs.remove(centralID)

        guard removed != nil else {
            return
        }

#if DEBUG
        print("[BLEChatManager] Peripheral Unsubscribed:", centralID)
#endif

#if DEBUG
        print(
            "[BLEChatManager] Is ready:",
            isReady(for: centralID)
        )
#endif

#if DEBUG
        print(
            "[BLEChatManager] Ready devices after unsubscribe:",
            readyDeviceIDs
        )
#endif

        // STEP89-㉔ 追加
        if !isReady(for: centralID) {
            delegate?.chatManagerDidBecomeNotReady(
                deviceID: centralID
            )
        }
    }

    public func peripheralDidStartAdvertising() {
#if DEBUG
        print("[BLEChatKit] Advertising started")
#endif
    }

    public func peripheralDidFailToAdvertise(
        error: Error
    ) {
#if DEBUG
        print("[BLEChatKit] Advertising failed:", error)
#else
        print("[BLEChatKit] Advertising failed")
#endif

        delegate?.chatManagerDidFail(error)
    }
    
    public func peripheralDidReceiveMessage(
        _ message: String,
        from centralID: UUID
    ) {
        delegate?.chatManagerDidReceiveMessage(
            message,
            from: centralID
        )
    }
    
    public func peripheralDidFinishEnqueuing(
        to centralID: UUID
    ) {
#if DEBUG
        print(
            "[BLEChatManager] Peripheral enqueue completed:",
            centralID
        )
#endif
    }
    
    
    public func peripheralDidFinishEnqueuing(
        messageID: UUID,
        to centralID: UUID
    ) {
#if DEBUG
        print(
            "[BLEChatManager] Message enqueue completed:",
            messageID,
            "to:",
            centralID
        )
#endif

        // ACK受信前なので送信完了通知は行わない
        // onSendCompleted?(messageID, centralID)
    }
    
    
    public func peripheralDidReceiveAcknowledgment(
        messageID: UUID,
        from centralID: UUID
    ) {
#if DEBUG
        print(
            "[BLEChatManager] Peripheral ACK confirmed:",
            messageID,
            "from:",
            centralID
        )
#endif

        // ACK確認後に正式な送信完了を通知
        onSendCompleted?(messageID, centralID)
    }

    
    public func peripheralDidFailToSend(
        messageID: UUID,
        to centralID: UUID,
        error: Error
    ) {
#if DEBUG
        print(
            "[BLEChatManager] Peripheral message failed:",
            messageID,
            "to:",
            centralID,
            "error:",
            error
        )
#else
        print("[BLEChatManager] Peripheral message failed")
#endif

        onSendFailed?(
            messageID,
            centralID,
            error
        )
    }
}
