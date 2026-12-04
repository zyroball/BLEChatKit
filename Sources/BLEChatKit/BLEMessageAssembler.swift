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
    private let completedHistory: BLECompletedMessageHistory
    private let lock = NSLock()
    
    // テストから受信バッファの状態を確認する
    internal var bufferedByteCount: Int
    {
        lock.lock()
        defer { lock.unlock() }

        return currentBufferSize()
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
            buffers.removeValue(forKey: key)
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

        let currentMessageSize = buffer.chunks.values.reduce(0) {
            $0 + $1.count
        }

        let newMessageSize =
            currentMessageSize + packet.payload.count

        let newTotalSize =
            currentBufferSize() + packet.payload.count

        // 1メッセージの上限を確認
        guard newMessageSize <= maxMessageSize
        else
        {
            buffers.removeValue(forKey: key)
            return nil
        }

        guard newTotalSize <= maxTotalBufferSize
        else
        {
            buffers.removeValue(forKey: key)
            return nil
        }

        // サイズに問題がなければ保存
        buffer.chunks[packet.chunkIndex] = packet.payload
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
        buffers.removeValue(forKey: key)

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
        buffers.removeValue(forKey: key)
        return true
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
        buffers = buffers.filter { _, buffer in
            now.timeIntervalSince(buffer.lastReceivedAt) < timeout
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
        completedHistory.reset()
    }
    
    
    public func reset(for deviceID: UUID)
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        buffers = buffers.filter { key, _ in
            key.deviceID != deviceID
        }
        completedHistory.reset(peer: deviceID)
    }
    
    private func currentBufferSize() -> Int
    {
        buffers.values.reduce(0)
        {
            total, buffer in
            total + buffer.chunks.values.reduce(0)
            {
                $0 + $1.count
            }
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
        buffers = buffers.filter { key, _ in
            key.deviceID != deviceID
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
