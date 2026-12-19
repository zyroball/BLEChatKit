//
//  BLEOutgoingPacketQueue.swift
//  BLEChatKit
//
//  Created by Yuhei on 2026/11/17.
//

import Foundation

final class BLEOutgoingPacketQueue {

    struct OutgoingPacket {
        let messageID: UUID
        let data: Data
        let isLastChunk: Bool
        let isControl: Bool
        let isDirectWrite: Bool
        let chunkIndex: Int?
        let totalChunks: Int?

        init(
            messageID: UUID,
            data: Data,
            isLastChunk: Bool,
            chunkIndex: Int? = nil,
            totalChunks: Int? = nil,
            isControl: Bool = false,
            isDirectWrite: Bool = false
        ) {
            self.messageID = messageID
            self.data = data
            self.isLastChunk = isLastChunk
            self.chunkIndex = chunkIndex
            self.totalChunks = totalChunks
            self.isControl = isControl
            self.isDirectWrite = isDirectWrite
        }
    }

    private var queues: [UUID: [OutgoingPacket]] = [:]
    private var controlScheduler = BLEControlPacketScheduler()
    // 送信待ちパケットが存在する全デバイスID
    var allDeviceIDs: [UUID] {
        Array(queues.keys)
    }
    
    func canEnqueueControl(messageID: UUID, for deviceID: UUID) -> Bool {
        let local = (queues[deviceID] ?? []).filter { $0.isControl }
        guard local.count < 128, !local.contains(where: { $0.messageID == messageID }) else { return false }
        return queues.values.reduce(0) { $0 + $1.filter { $0.isControl }.count } < 512
    }

    // MARK: - パケット追加

    func enqueue(
        _ packets: [OutgoingPacket],
        for deviceID: UUID
    ) {
        queues[deviceID, default: []].append(contentsOf: packets)
        controlScheduler.didEnqueue(controls: packets.filter { $0.isControl }.count, for: deviceID)
    }
    
    // MARK: - 先頭パケット取得

    func peek(for deviceID: UUID) -> OutgoingPacket? {

        return queues[deviceID]?.first
    }
    
    // Called only before starting a new physical write. Once writing begins,
    // peek/dequeue must continue to refer to the same head packet.
    func selectNext(for deviceID: UUID) -> OutgoingPacket? {
        guard var queue = queues[deviceID],
              let index = controlScheduler.nextIndex(in: queue, for: deviceID, isControl: { $0.isControl }) else {
            return nil
        }
        if index != 0 {
            let packet = queue.remove(at: index)
            queue.insert(packet, at: 0)
            queues[deviceID] = queue
        }
        return queue.first
    }

    // MARK: - 先頭パケット削除

    @discardableResult
    func dequeue(for deviceID: UUID) -> OutgoingPacket? {

        guard var queue = queues[deviceID],
              !queue.isEmpty
        else {
            return nil
        }

        let packet = queue.removeFirst()
        controlScheduler.didSend(isControl: packet.isControl, for: deviceID)

        if queue.isEmpty {
            queues.removeValue(forKey: deviceID)
            controlScheduler.clear(for: deviceID)
        } else {
            queues[deviceID] = queue
        }

        return packet
    }
    
    // MARK: - デバイス別キュー削除

    func clear(for deviceID: UUID) {

        queues.removeValue(forKey: deviceID)
        controlScheduler.clear(for: deviceID)
    }
    
    // MARK: - パケット数取得

    func count(for deviceID: UUID) -> Int {

        return queues[deviceID]?.count ?? 0
    }
    
    // MARK: - 送信待ちメッセージID取得

    func messageIDs(for deviceID: UUID) -> [UUID] {

        let packets = queues[deviceID] ?? []

        var messageIDs: [UUID] = []
        var seenIDs: Set<UUID> = []

        for packet in packets {
            if !packet.isControl, !packet.isDirectWrite, seenIDs.insert(packet.messageID).inserted {
                messageIDs.append(packet.messageID)
            }
        }

        return messageIDs
    }
    
    func directWriteIDs(for deviceID: UUID) -> [UUID] {
        (queues[deviceID] ?? []).filter { $0.isDirectWrite }.map { $0.messageID }
    }

    // MARK: - メッセージの送信待ち確認
    func contains(messageID: UUID,
                  for deviceID: UUID) -> Bool
    {

        return queues[deviceID]?.contains {
            !$0.isControl && $0.messageID == messageID
        } ?? false
    }
    
    // MARK: - メッセージ単位のキュー削除
    func removePackets(messageID: UUID,
                       for deviceID: UUID,
                       preservingFirstPacket: Bool = false)
    {
        guard let queue = queues[deviceID] else {
            return
        }

        // 指定メッセージの先頭パケットだけを保護
        let preservedPacket: OutgoingPacket?

        if preservingFirstPacket,
           let firstPacket = queue.first,
           !firstPacket.isControl, !firstPacket.isDirectWrite, firstPacket.messageID == messageID {

            preservedPacket = firstPacket

        } else {

            preservedPacket = nil
        }
        var remainingPackets = queue.filter {
            $0.isControl || $0.isDirectWrite || $0.messageID != messageID
        }

        if let preservedPacket {
            remainingPackets.insert(preservedPacket, at: 0)
        }

        if remainingPackets.isEmpty {
            queues.removeValue(forKey: deviceID)
            controlScheduler.clear(for: deviceID)
        } else {
            queues[deviceID] = remainingPackets
        }
    }
}


/// Prioritize up to four consecutive ACKs while retaining FIFO within each
/// packet kind. Data gets a turn even when new ACKs arrive continuously.
struct BLEControlPacketScheduler {
    private var consecutiveControls: [UUID: Int] = [:]
    private var pendingControls: [UUID: Int] = [:]
    private let maximumControlBurst = 4

    func nextIndex<Packet>(in packets: [Packet], for peer: UUID,
                           isControl: (Packet) -> Bool) -> Int? {
        guard !packets.isEmpty else { return nil }
        guard pendingControls[peer, default: 0] > 0 else { return 0 }
        if consecutiveControls[peer, default: 0] >= maximumControlBurst {
            return packets.firstIndex(where: { !isControl($0) }) ?? 0
        }
        return packets.firstIndex(where: isControl) ?? 0
    }

    mutating func didEnqueue(controls: Int, for peer: UUID) {
        guard controls > 0 else { return }
        pendingControls[peer, default: 0] += controls
    }

    mutating func didSend(isControl: Bool, for peer: UUID) {
        if isControl {
            consecutiveControls[peer] = min(maximumControlBurst, consecutiveControls[peer, default: 0] + 1)
            let remaining = pendingControls[peer, default: 0] - 1
            if remaining > 0 {
                pendingControls[peer] = remaining
            } else {
                pendingControls.removeValue(forKey: peer)
            }
        } else {
            consecutiveControls.removeValue(forKey: peer)
        }
    }

    mutating func clear(for peer: UUID) {
        consecutiveControls.removeValue(forKey: peer)
        pendingControls.removeValue(forKey: peer)
    }

    mutating func clearAll() {
        consecutiveControls.removeAll()
        pendingControls.removeAll()
    }
}
