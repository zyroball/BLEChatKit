import Foundation

/// Owns a notification drain per peer. A drained delegate may enqueue more
/// data synchronously; the old owner must release and arrange another drain.
@MainActor
final class BLESendLoopGate {
    private var owners: [UUID: UUID] = [:]

    func begin(peer: UUID) -> UUID? {
        guard owners[peer] == nil else { return nil }
        let token = UUID()
        owners[peer] = token
        return token
    }

    func owns(peer: UUID, token: UUID) -> Bool { owners[peer] == token }

    func end(peer: UUID, token: UUID) {
        if owns(peer: peer, token: token) { owners.removeValue(forKey: peer) }
    }

    func invalidate(peer: UUID) { owners.removeValue(forKey: peer) }
    func invalidateAll() { owners.removeAll() }

    func notifyDrained(peer: UUID, token: UUID, notify: () -> Void,
                       hasPending: () -> Bool, resume: () -> Void) {
        guard owns(peer: peer, token: token) else { return }
        notify()
        // A stop/unsubscribe during the callback invalidates this owner.
        guard owns(peer: peer, token: token) else { return }
        end(peer: peer, token: token)
        if hasPending() { resume() }
    }
}
