import Foundation

/// Tracks accepted logical sends across both routes of a manager.
/// Reservations include encoded data retained for retries.
@MainActor
final class BLESendLedger {
    private struct Key: Hashable {
        let peer: UUID
        let message: UUID
    }
    private struct Entry { let caller: UUID; let bytes: Int; var finalSubmitted = false }
    private var active: [Key: Entry] = [:]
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

    var reservedBytes: Int { active.values.reduce(0) { $0 + $1.bytes } }

    func reserve(message: UUID, wire: UUID, peer: UUID, bytes: Int) throws {
        let key = Key(peer: peer, message: wire)
        let historyKey = Key(peer: peer, message: message)
        let time = now()
        recent = recent.filter { time - $0.value < retention }
        guard active[key] == nil, recent[historyKey] == nil,
              !active.contains(where: { $0.key.peer == peer && $0.value.caller == message }) else {
            throw BLETransportError.invalidMessage
        }
        let perPeer = active.filter { $0.key.peer == peer }
        guard bytes > 0, bytes <= peerBytes, bytes <= totalBytes,
              perPeer.count < peerCount, active.count < totalCount,
              perPeer.values.reduce(0, { $0 + $1.bytes }) <= peerBytes - bytes,
              reservedBytes <= totalBytes - bytes else {
            throw BLESendError.queueFull
        }
        active[key] = Entry(caller: message, bytes: bytes)
    }

    func callerID(wire: UUID, peer: UUID) -> UUID? {
        active[Key(peer: peer, message: wire)]?.caller
    }

    func markFinalSubmitted(wire: UUID, peer: UUID) {
        active[Key(peer: peer, message: wire)]?.finalSubmitted = true
    }

    func canAcceptACK(wire: UUID, peer: UUID) -> Bool {
        active[Key(peer: peer, message: wire)]?.finalSubmitted == true
    }

    /// Returns the original caller ID once, before external notification.
    func finish(wire: UUID, peer: UUID) -> UUID? {
        guard let entry = active.removeValue(forKey: Key(peer: peer, message: wire)) else { return nil }
        if recentLimit > 0 {
            let time = now()
            recent = recent.filter { time - $0.value < retention }
            if recent.count >= recentLimit, let oldest = recent.min(by: { $0.value < $1.value })?.key {
                recent.removeValue(forKey: oldest)
            }
            recent[Key(peer: peer, message: entry.caller)] = time
        }
        return entry.caller
    }
}
