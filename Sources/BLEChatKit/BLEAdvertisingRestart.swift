import Foundation

// Invalidate outstanding polls when the desired name or radio lifecycle changes.
struct BLEAdvertisingRestart {
    enum Step { case ignore, wait, start, timeout }
    private var token: UUID?
    private var remaining = 0

    mutating func begin() -> UUID {
        let id = UUID()
        token = id
        remaining = 10
        return id
    }

    mutating func cancel() { token = nil }

    mutating func poll(_ id: UUID, advertising: Bool, nameChanged: Bool) -> Step {
        guard id == token else { return .ignore }
        if !advertising {
            cancel()
            return .start
        }
        guard remaining > 0 else {
            cancel()
            return nameChanged ? .timeout : .ignore
        }
        remaining -= 1
        return .wait
    }
}
