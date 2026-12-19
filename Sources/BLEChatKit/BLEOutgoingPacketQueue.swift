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
        let chunkIndex: Int?
        let totalChunks: Int?

        init(
            messageID: UUID,
            data: Data,
            isLastChunk: Bool,
            chunkIndex: Int? = nil,
            totalChunks: Int? = nil,
            isControl: Bool = false
        ) {
            self.messageID = messageID
            self.data = data
            self.isLastChunk = isLastChunk
            self.chunkIndex = chunkIndex
            self.totalChunks = totalChunks
            self.isControl = isControl
        }
    }

    private var queues: [UUID: [OutgoingPacket]] = [:]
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
        queues[deviceID, default: []].append(
            contentsOf: packets
        )
    }
    
    // MARK: - 先頭パケット取得

    func peek(for deviceID: UUID) -> OutgoingPacket? {

        return queues[deviceID]?.first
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

        if queue.isEmpty {
            queues.removeValue(forKey: deviceID)
        } else {
            queues[deviceID] = queue
        }

        return packet
    }
    
    // MARK: - デバイス別キュー削除

    func clear(for deviceID: UUID) {

        queues.removeValue(forKey: deviceID)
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
            if !packet.isControl, seenIDs.insert(packet.messageID).inserted {
                messageIDs.append(packet.messageID)
            }
        }

        return messageIDs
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
           !firstPacket.isControl, firstPacket.messageID == messageID {

            preservedPacket = firstPacket

        } else {

            preservedPacket = nil
        }
        var remainingPackets = queue.filter {
            $0.isControl || $0.messageID != messageID
        }

        if let preservedPacket {
            remainingPackets.insert(preservedPacket, at: 0)
        }

        if remainingPackets.isEmpty {
            queues.removeValue(forKey: deviceID)
        } else {
            queues[deviceID] = remainingPackets
        }
    }
}
