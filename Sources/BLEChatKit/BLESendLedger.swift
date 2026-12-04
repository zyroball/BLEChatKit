import Foundation

/// Tracks accepted logical sends across both routes of a manager.
/// Reservations include encoded data retained for retries.
@MainActor
final class BLESendLedger {
    private struct Key: Hashable {
        let peer: UUID
        let message: UUID
    }
    private var active: [Key: Int] = [:]
    private var recent: [Key: TimeInterval] = [:]
    private let peerBytes: Int
    private let totalBytes: Int
    private let peerCount: Int
    private let totalCount: Int
    private let retention: TimeInterval
    private let recentLimit: Int
    private let now: () -> TimeInterval

    init(peerBytes: Int = 2_097_152, totalBytes: Int = 10_485_760,
         peerCount: Int = 20, totalCount: Int = 100,
         retention: TimeInterval = 300, recentLimit: Int = 1_000,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.peerBytes = peerBytes
        self.totalBytes = totalBytes
        self.peerCount = peerCount
        self.totalCount = totalCount
        self.retention = retention
        self.recentLimit = recentLimit
        self.now = now
    }

    var reservedBytes: Int { active.values.reduce(0, +) }

    func reserve(message: UUID, peer: UUID, bytes: Int) throws {
        let key = Key(peer: peer, message: message)
        let time = now()
        recent = recent.filter { time - $0.value < retention }
        guard active[key] == nil, recent[key] == nil else {
            throw BLETransportError.invalidMessage
        }
        let perPeer = active.filter { $0.key.peer == peer }
        guard bytes > 0, bytes <= peerBytes, bytes <= totalBytes,
              perPeer.count < peerCount, active.count < totalCount,
              active.count + recent.count < recentLimit,
              perPeer.values.reduce(0, +) <= peerBytes - bytes,
              reservedBytes <= totalBytes - bytes else {
            throw BLESendError.queueFull
        }
        active[key] = bytes
    }

    /// Returns true once per accepted send. Call before notifying clients.
    @discardableResult
    func finish(message: UUID, peer: UUID) -> Bool {
        let key = Key(peer: peer, message: message)
        guard active.removeValue(forKey: key) != nil else { return false }
        recent[key] = now()
        return true
    }
}
