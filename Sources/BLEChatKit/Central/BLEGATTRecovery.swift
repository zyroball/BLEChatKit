import Foundation

/// One preparation episode per peer. A successful subscription ends the episode.
/// Tokens invalidate delayed work even if a later session reaches the same step.
struct BLEGATTRecovery {
    enum Stage: Equatable {
        case services, characteristics, subscribe, cancelling, backoff, reconnect
    }
    struct Step {
        let stage: Stage
        let attempt: Int
        let started: TimeInterval
        let due: TimeInterval
        let token = UUID()
    }

    private(set) var steps: [UUID: Step] = [:]
    static let lifetime: TimeInterval = 60

    @discardableResult
    mutating func advance(_ peer: UUID, to stage: Stage, now: TimeInterval) -> Step? {
        let old = steps[peer]
        var attempt = old?.attempt ?? 0
        let start = old?.started ?? now
        let limit = start + Self.lifetime
        let delay: TimeInterval
        switch stage {
        case .services:
            guard old == nil || old?.stage == .reconnect ||
                    old?.stage == .characteristics || old?.stage == .subscribe else { return nil }
            delay = 10
        case .characteristics:
            guard old?.stage == .services else { return nil }
            delay = 10
        case .subscribe:
            guard old?.stage == .characteristics else { return nil }
            delay = 10
        case .cancelling:
            guard let old, old.stage != .cancelling, old.stage != .backoff else { return nil }
            delay = 5
        case .backoff:
            guard old?.stage == .cancelling || old?.stage == .reconnect,
                  attempt < 2, now < limit else { return nil }
            attempt += 1
            delay = TimeInterval(attempt)
        case .reconnect:
            guard let old, old.stage == .backoff, now >= old.due, now < limit else { return nil }
            delay = 10
        }
        let step = Step(stage: stage, attempt: attempt, started: start, due: min(now + delay, limit))
        steps[peer] = step
        return step
    }

    func current(_ peer: UUID, token: UUID) -> Step? {
        guard let step = steps[peer], step.token == token else { return nil }
        return step
    }

    mutating func cancel(_ peer: UUID) { steps.removeValue(forKey: peer) }
    mutating func cancelAll() { steps.removeAll() }
}
