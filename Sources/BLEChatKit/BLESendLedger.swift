import Foundation

/// Bounds outstanding logical sends. The public ID is also the wire ID:
/// reusing it denotes retrying the same logical message, not new content.
/// Local generations distinguish callbacks, not ACK packets.
@MainActor
final class BLESendLedger {
    private struct Key: Hashable {
        let peer: UUID
        let message: UUID
    }
    private struct Entry {
        let caller: UUID
        let bytes: Int
        let generation = UUID()
        var finalSubmitted = false
    }
    private var active: [Key: Entry] = [:]
    private let peerBytes: Int
    private let totalBytes: Int
    private let peerCount: Int
    private let totalCount: Int

    init(peerBytes: Int = 2_097_152, totalBytes: Int = 10_485_760,
         peerCount: Int = 20, totalCount: Int = 100) {
        self.peerBytes = peerBytes
        self.totalBytes = totalBytes
        self.peerCount = peerCount
        self.totalCount = totalCount
    }

    var reservedBytes: Int { active.values.reduce(0) { $0 + $1.bytes } }

    func reserve(message: UUID, wire: UUID, peer: UUID, bytes: Int) throws {
        let key = Key(peer: peer, message: wire)
        guard message == wire, active[key] == nil else {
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

    func generation(wire: UUID, peer: UUID) -> UUID? {
        active[Key(peer: peer, message: wire)]?.generation
    }

    func markFinalSubmitted(wire: UUID, peer: UUID) {
        active[Key(peer: peer, message: wire)]?.finalSubmitted = true
    }

    func canAcceptACK(wire: UUID, peer: UUID) -> Bool {
        active[Key(peer: peer, message: wire)]?.finalSubmitted == true
    }

    /// Returns the original caller ID once for the current accepted send.
    func finish(wire: UUID, peer: UUID) -> UUID? {
        active.removeValue(forKey: Key(peer: peer, message: wire))?.caller
    }
}
