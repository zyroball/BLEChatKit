import Foundation
import XCTest
@testable import BLEChatKit

final class BLEGATTRecoveryTests: XCTestCase {
    func testOnlyTwoRetriesAfterDisconnectWithBackoff() throws {
        var state = BLEGATTRecovery()
        let id = UUID()
        state.advance(id, to: .services, now: 0)
        for attempt in 1...2 {
            let now = Double(attempt * 5)
            XCTAssertNil(state.advance(id, to: .backoff, now: now))
            XCTAssertNotNil(state.advance(id, to: .cancelling, now: now))
            XCTAssertNil(state.advance(id, to: .cancelling, now: now))
            let wait = try XCTUnwrap(state.advance(id, to: .backoff, now: now))
            XCTAssertEqual(wait.attempt, attempt)
            XCTAssertEqual(wait.due, now + Double(attempt))
            XCTAssertNil(state.advance(id, to: .reconnect, now: now))
            XCTAssertNotNil(state.advance(id, to: .reconnect, now: wait.due))
            XCTAssertNotNil(state.advance(id, to: .services, now: wait.due))
        }
        state.advance(id, to: .cancelling, now: 15)
        XCTAssertNil(state.advance(id, to: .backoff, now: 15))
    }

    func testServiceChangesNeverExtendEpisodeOrReviveOldTimeout() throws {
        var state = BLEGATTRecovery()
        let id = UUID()
        let first = try XCTUnwrap(state.advance(id, to: .services, now: 0))
        XCTAssertEqual(first.due, 10)
        XCTAssertNil(state.advance(id, to: .services, now: 1))
        XCTAssertNil(state.advance(id, to: .subscribe, now: 1))
        for time in stride(from: 1, through: 57, by: 4) {
            state.advance(id, to: .characteristics, now: Double(time))
            state.advance(id, to: .subscribe, now: Double(time + 1))
            state.advance(id, to: .services, now: Double(time + 2))
        }
        XCTAssertNil(state.current(id, token: first.token))
        XCTAssertEqual(state.steps[id]?.due, 60)
        state.advance(id, to: .cancelling, now: 60)
        XCTAssertNil(state.advance(id, to: .backoff, now: 60))
    }

    func testCancellationIsPeerScopedAndShutdownInvalidatesEveryTimer() throws {
        var state = BLEGATTRecovery()
        let a = UUID(), b = UUID()
        state.advance(a, to: .services, now: 0)
        let other = try XCTUnwrap(state.advance(b, to: .services, now: 0))
        state.advance(a, to: .cancelling, now: 1)
        let wait = try XCTUnwrap(state.advance(a, to: .backoff, now: 2))
        state.cancel(a)
        XCTAssertNil(state.advance(a, to: .reconnect, now: 3))
        state.advance(a, to: .services, now: 4)
        XCTAssertNil(state.current(a, token: wait.token))
        XCTAssertNotNil(state.current(b, token: other.token))
        state.cancelAll()
        XCTAssertTrue(state.steps.isEmpty)
        XCTAssertNil(state.current(b, token: other.token))
    }

    func testFailureAtEachPreparationStageAndFailedReconnect() throws {
        for stage in [BLEGATTRecovery.Stage.services, .characteristics, .subscribe] {
            var state = BLEGATTRecovery()
            let id = UUID()
            state.advance(id, to: .services, now: 0)
            if stage != .services { state.advance(id, to: .characteristics, now: 1) }
            if stage == .subscribe { state.advance(id, to: .subscribe, now: 2) }
            let step = try XCTUnwrap(state.steps[id])
            XCTAssertEqual(state.advance(id, to: .cancelling, now: step.due)?.due, step.due + 5)
            state.advance(id, to: .backoff, now: 14)
            state.advance(id, to: .reconnect, now: 15)
            XCTAssertEqual(state.advance(id, to: .backoff, now: 16)?.attempt, 2)
            XCTAssertNil(state.advance(id, to: .reconnect, now: 61))
        }
    }
}
