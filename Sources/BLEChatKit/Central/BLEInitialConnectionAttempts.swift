import Foundation

/// The app-requested connect lifecycle is independent of automatic GATT recovery.
/// Only a confirmed terminal callback (or radio reset) releases a cancelled peer.
struct BLEInitialConnectionAttempts {
    enum Phase: Equatable {
        case connecting, cancelling, awaitingDisconnect
    }

    struct Step {
        let phase: Phase
        let due: TimeInterval?
        let token = UUID()
    }

    enum Connected: Equatable {
        case accept, timeout, cancelAgain
    }

    enum Completion: Equatable {
        case failed, timedOut, cancelled
    }

    static let timeoutInterval: TimeInterval = 10
    static let cancellationInterval: TimeInterval = 5
    private(set) var steps: [UUID: Step] = [:]

    @discardableResult
    mutating func begin(_ id: UUID, now: TimeInterval) -> Step? {
        guard steps[id] == nil else { return nil }
        let step = Step(phase: .connecting, due: now + Self.timeoutInterval)
        steps[id] = step
        return step
    }

    func current(_ id: UUID, token: UUID) -> Step? {
        guard let step = steps[id], step.token == token else { return nil }
        return step
    }

    mutating func connected(_ id: UUID, now: TimeInterval) -> Connected? {
        guard let step = steps[id] else { return nil }
        guard step.phase == .connecting, let due = step.due else { return .cancelAgain }
        guard now < due else { return .timeout }
        steps.removeValue(forKey: id)
        return .accept
    }

    mutating func timeout(_ id: UUID, token: UUID, now: TimeInterval) -> Step? {
        guard let step = current(id, token: token), step.phase == .connecting,
              let due = step.due, now >= due else { return nil }
        let cancellation = Step(phase: .cancelling, due: now + Self.cancellationInterval)
        steps[id] = cancellation
        return cancellation
    }

    mutating func expireCancellation(_ id: UUID, token: UUID, now: TimeInterval) -> Bool {
        guard let step = current(id, token: token), step.phase == .cancelling,
              let due = step.due, now >= due else { return false }
        cancel(id)
        return true
    }

    mutating func cancel(_ id: UUID) {
        guard let step = steps[id], step.phase != .awaitingDisconnect else { return }
        steps[id] = Step(phase: .awaitingDisconnect, due: nil)
    }

    mutating func finish(_ id: UUID, now: TimeInterval) -> Completion? {
        guard let step = steps.removeValue(forKey: id) else { return nil }
        guard step.phase == .connecting, let due = step.due else { return .cancelled }
        return now >= due ? .timedOut : .failed
    }

    mutating func cancelAll() {
        steps.removeAll()
    }
}
