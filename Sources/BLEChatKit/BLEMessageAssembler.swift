//
//  BLEMessageAssembler.swift
//  BLEChatKit
//
//  Created by Yuhei on 2026/11/15.
//


import Foundation

public final class BLEMessageAssembler
{
    private struct MessageBuffer {

        let totalChunks: Int

        let createdAt: Date

        var lastReceivedAt: Date

        var chunks: [Int: Data] = [:]

        var byteCount = 0
    }
    // 1メッセージの最大サイズ：1MB
    private let maxMessageSize = 1_048_576

    // 全受信バッファの最大サイズ：10MB
    private let maxTotalBufferSize = 10_485_760
    
    private let maxPendingMessages = 100
    private let maxChunksPerMessage = 10_000
    
    private let timeout: TimeInterval = 30
    
    internal var nowProvider: () -> Date = {
        Date()
    }

    private struct MessageKey: Hashable
    {
        let deviceID: UUID
        let messageID: UUID
    }

    private var buffers: [MessageKey: MessageBuffer] = [:]
    private var totalBufferedBytes = 0
    private let completedHistory: BLECompletedMessageHistory
    private let lock = NSLock()
    
    // テストから受信バッファの状態を確認する
    internal var bufferedByteCount: Int
    {
        lock.lock()
        defer { lock.unlock() }

        return totalBufferedBytes
    }

    internal var pendingMessageCount: Int
    {
        lock.lock()
        defer { lock.unlock() }

        return buffers.count
    }

    public init() { completedHistory = BLECompletedMessageHistory() }

    init(completedHistory: BLECompletedMessageHistory) {
        self.completedHistory = completedHistory
    }
    
    @discardableResult
    public func append(_ packet: BLEMessagePacket,
                       from deviceID: UUID) -> Data?
    {

        lock.lock()
        defer
        {
            lock.unlock()
        }

        removeExpiredMessagesLocked()

        guard packet.totalChunks > 0,
              packet.totalChunks <= maxChunksPerMessage,
              packet.chunkIndex >= 0,
              packet.chunkIndex < packet.totalChunks
        else {
            return nil
        }

        let key = MessageKey(
            deviceID: deviceID,
            messageID: packet.messageID
        )
        
        
        if completedHistory.contains(peer: deviceID, messageID: packet.messageID, now: nowProvider()) {
            removeBuffer(for: key)
            return nil
        }

        if buffers[key] == nil
        {
            guard buffers.count < maxPendingMessages
            else
            {
                return nil
            }

            buffers[key] = MessageBuffer(
                totalChunks: packet.totalChunks,
                createdAt: nowProvider(),
                lastReceivedAt: nowProvider()
            )
        }

        guard var buffer = buffers[key],
              buffer.totalChunks == packet.totalChunks
        else {
            return nil
        }
        
        // 受信済みのチャンクは上書きしない
        if buffer.chunks[packet.chunkIndex] != nil
        {
            return nil
        }

        let newMessageSize = buffer.byteCount + packet.payload.count
        let newTotalSize = totalBufferedBytes + packet.payload.count

        // 1メッセージの上限を確認
        guard newMessageSize <= maxMessageSize
        else
        {
            removeBuffer(for: key)
            return nil
        }

        guard newTotalSize <= maxTotalBufferSize
        else
        {
            removeBuffer(for: key)
            return nil
        }

        // サイズに問題がなければ保存
        buffer.chunks[packet.chunkIndex] = packet.payload
        buffer.byteCount = newMessageSize
        totalBufferedBytes = newTotalSize
        buffer.lastReceivedAt = nowProvider()
        buffers[key] = buffer

        guard buffer.chunks.count == buffer.totalChunks
        else
        {
            return nil
        }

        var result = Data()

        for index in 0..<buffer.totalChunks
        {
            guard let chunk = buffer.chunks[index]
            else
            {
                return nil
            }

            result.append(chunk)
        }
        removeBuffer(for: key)

        return result
    }
    
    public func isMessageCompleted(
        messageID: UUID,
        from deviceID: UUID
    ) -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }

        removeExpiredMessagesLocked()

        return completedHistory.contains(peer: deviceID, messageID: messageID, now: nowProvider())
    }

    /// Receive-path lookup. A valid duplicate renews its bounded history
    /// entry so a retry spanning the original expiry is not split into
    /// discarded prefix and incomplete suffix. The public query stays read-only.
    func isDuplicatePacket(_ packet: BLEMessagePacket, from deviceID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        removeExpiredMessagesLocked()

        guard packet.totalChunks > 0,
              packet.totalChunks <= maxChunksPerMessage,
              packet.chunkIndex >= 0,
              packet.chunkIndex < packet.totalChunks else {
            return false
        }
        let key = MessageKey(deviceID: deviceID, messageID: packet.messageID)
        guard completedHistory.contains(peer: deviceID, messageID: packet.messageID,
                                        now: nowProvider(), renew: true) else { return false }
        removeBuffer(for: key)
        return true
    }

    enum DuplicateDisposition {
        case discard
        case acknowledge
    }

    /// A replay still renews the receipt history on every valid chunk.
    /// Only its final chunk needs an ACK because a sender retries the full message.
    func duplicateDisposition(_ packet: BLEMessagePacket, from deviceID: UUID) -> DuplicateDisposition? {
        guard isDuplicatePacket(packet, from: deviceID) else { return nil }
        return packet.chunkIndex == packet.totalChunks - 1 ? .acknowledge : .discard
    }

    public func removeExpiredMessages()
    {
        lock.lock()
        defer { lock.unlock() }

        removeExpiredMessagesLocked()
        completedHistory.removeExpired(now: nowProvider())
    }

    
    private func removeExpiredMessagesLocked() {
        let now = nowProvider()

        // 未完成メッセージの期限切れ処理
        let expiredKeys = buffers.compactMap { key, buffer in
            now.timeIntervalSince(buffer.lastReceivedAt) >= timeout ? key : nil
        }
        for key in expiredKeys {
            removeBuffer(for: key)
        }

    }
    
    public func reset()
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        buffers.removeAll()
        totalBufferedBytes = 0
        completedHistory.reset()
    }
    
    
    public func reset(for deviceID: UUID)
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        let keys = buffers.keys.filter { $0.deviceID == deviceID }
        for key in keys {
            removeBuffer(for: key)
        }
        completedHistory.reset(peer: deviceID)
    }
    
    private func removeBuffer(for key: MessageKey) {
        if let buffer = buffers.removeValue(forKey: key) {
            totalBufferedBytes -= buffer.byteCount
        }
    }

    public func markMessageCompleted(
        messageID: UUID,
        from deviceID: UUID
    ) {
        lock.lock()
        defer {
            lock.unlock()
        }

        removeExpiredMessagesLocked()

        completedHistory.mark(peer: deviceID, messageID: messageID, now: nowProvider())
    }
    
    public func resetPendingMessages(for deviceID: UUID) {
        lock.lock()
        defer {
            lock.unlock()
        }

        // 未完成の受信バッファだけ削除
        let keys = buffers.keys.filter { $0.deviceID == deviceID }
        for key in keys {
            removeBuffer(for: key)
        }

        // 完成済みMessage IDは保持する
        // completedMessagesは変更しない
    }
    
    public func resetAllPendingMessages() {
        lock.lock()
        defer {
            lock.unlock()
        }

        // 未完成メッセージだけを破棄
        buffers.removeAll()
        totalBufferedBytes = 0

        // 完成済みMessage IDは保持
    }
}

/// Only completed IDs are shared between the Manager's two receive routes.
/// Never merge distinct CoreBluetooth UUIDs or share partial packet buffers.
/// Standalone assemblers each own a history; all production calls are on MainActor.
final class BLECompletedMessageHistory {
    private struct Key: Hashable {
        let peer: UUID
        let messageID: UUID
    }
    private let lock = NSLock()
    private var entries: [Key: Date] = [:]
    private let retention: TimeInterval = 300
    private let limit = 1_000

    func contains(peer: UUID, messageID: UUID, now: Date, renew: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        expire(now: now)
        let key = Key(peer: peer, messageID: messageID)
        guard entries[key] != nil else { return false }
        if renew { entries[key] = now }
        return true
    }

    func mark(peer: UUID, messageID: UUID, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        expire(now: now)
        entries[Key(peer: peer, messageID: messageID)] = now
        if entries.count > limit, let oldest = entries.min(by: { $0.value < $1.value })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    func removeExpired(now: Date) {
        lock.lock()
        defer { lock.unlock() }
        expire(now: now)
    }

    private func expire(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value) < retention }
    }

    func reset(peer: UUID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let peer {
            entries = entries.filter { $0.key.peer != peer }
        } else {
            entries.removeAll()
        }
    }
}
