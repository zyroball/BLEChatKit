import Foundation
import XCTest
@testable import BLEChatKit

final class BLEInitialConnectionAttemptsTests: XCTestCase {
    func testConnectBeforeDeadlineAcceptsAndInvalidatesTimer() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let step = try XCTUnwrap(attempts.begin(id, now: 100))
        XCTAssertEqual(step.due, 110)
        XCTAssertNil(attempts.timeout(id, token: step.token, now: 109.999))
        XCTAssertEqual(attempts.connected(id, now: 109.999), .accept)
        XCTAssertNil(attempts.current(id, token: step.token))
        XCTAssertNil(attempts.finish(id, now: 110))
    }

    func testBoundaryAndLateConnectNeverAccept() throws {
        for time in [10.0, 10.001, 30.0] {
            var attempts = BLEInitialConnectionAttempts()
            let id = UUID()
            let step = try XCTUnwrap(attempts.begin(id, now: 0))
            XCTAssertEqual(attempts.connected(id, now: time), .timeout)
            let cancellation = try XCTUnwrap(attempts.timeout(id, token: step.token, now: time))
            XCTAssertEqual(cancellation.due, time + 5)
            XCTAssertEqual(attempts.connected(id, now: time + 1), .cancelAgain)
            XCTAssertEqual(attempts.steps[id]?.token, cancellation.token)
            XCTAssertNil(attempts.timeout(id, token: step.token, now: time + 2))
        }
    }

    func testDuplicateRequestDoesNotExtendDeadline() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        XCTAssertNil(attempts.begin(id, now: 9))
        XCTAssertEqual(attempts.steps[id]?.token, first.token)
        XCTAssertEqual(attempts.steps[id]?.due, 10)
    }

    func testTimeoutThenTerminalCallbackSuppressesSecondFailure() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        XCTAssertNotNil(attempts.timeout(id, token: first.token, now: 10))
        XCTAssertNil(attempts.begin(id, now: 11))
        XCTAssertEqual(attempts.finish(id, now: 11), .cancelled)
        XCTAssertNil(attempts.finish(id, now: 12))
        XCTAssertNotNil(attempts.begin(id, now: 12))
    }

    func testMissingCancellationCallbackKeepsPeerProtected() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        let cancellation = try XCTUnwrap(attempts.timeout(id, token: first.token, now: 10))
        XCTAssertFalse(attempts.expireCancellation(id, token: cancellation.token, now: 14.999))
        XCTAssertTrue(attempts.expireCancellation(id, token: cancellation.token, now: 15))
        XCTAssertEqual(attempts.steps[id]?.phase, .awaitingDisconnect)
        XCTAssertNil(attempts.steps[id]?.due)
        XCTAssertFalse(attempts.expireCancellation(id, token: cancellation.token, now: 16))
        XCTAssertNil(attempts.begin(id, now: 100))
        XCTAssertEqual(attempts.connected(id, now: 100), .cancelAgain)
        XCTAssertEqual(attempts.finish(id, now: 101), .cancelled)
        XCTAssertNotNil(attempts.begin(id, now: 102))
    }

    func testManualCancellationInvalidatesInitialDeadline() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        attempts.cancel(id)
        XCTAssertNil(attempts.timeout(id, token: first.token, now: 10))
        XCTAssertEqual(attempts.connected(id, now: 11), .cancelAgain)
        XCTAssertNil(attempts.begin(id, now: 11))
        XCTAssertEqual(attempts.finish(id, now: 12), .cancelled)
    }

    func testStopDuringCancellationInvalidatesGraceDeadline() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        let cancellation = try XCTUnwrap(attempts.timeout(id, token: first.token, now: 10))
        attempts.cancel(id)
        XCTAssertFalse(attempts.expireCancellation(id, token: cancellation.token, now: 20))
        XCTAssertNil(attempts.begin(id, now: 20))
        XCTAssertEqual(attempts.finish(id, now: 20), .cancelled)
    }

    func testEarlyFailureAndDeadlineFailureAreDistinct() {
        for time in [9.999, 10, 11] {
            var attempts = BLEInitialConnectionAttempts()
            let id = UUID()
            attempts.begin(id, now: 0)
            XCTAssertEqual(attempts.finish(id, now: time), time < 10 ? .failed : .timedOut)
            XCTAssertNil(attempts.finish(id, now: time))
        }
    }

    func testOldTimerCannotAffectNewAttempt() throws {
        var attempts = BLEInitialConnectionAttempts()
        let id = UUID()
        let old = try XCTUnwrap(attempts.begin(id, now: 0))
        XCTAssertEqual(attempts.finish(id, now: 1), .failed)
        let latest = try XCTUnwrap(attempts.begin(id, now: 2))
        XCTAssertNil(attempts.timeout(id, token: old.token, now: 12))
        XCTAssertNotNil(attempts.timeout(id, token: latest.token, now: 12))
    }

    func testPeersHaveIndependentDeadlines() throws {
        var attempts = BLEInitialConnectionAttempts()
        let a = UUID(), b = UUID()
        let first = try XCTUnwrap(attempts.begin(a, now: 0))
        let second = try XCTUnwrap(attempts.begin(b, now: 2))
        XCTAssertNotNil(attempts.timeout(a, token: first.token, now: 10))
        XCTAssertNotNil(attempts.current(b, token: second.token))
        XCTAssertEqual(attempts.connected(b, now: 11), .accept)
        XCTAssertEqual(attempts.steps[a]?.phase, .cancelling)
    }

    func testRadioResetInvalidatesBothConnectingAndCancellingPeers() throws {
        var attempts = BLEInitialConnectionAttempts()
        let a = UUID(), b = UUID()
        let first = try XCTUnwrap(attempts.begin(a, now: 0))
        let second = try XCTUnwrap(attempts.begin(b, now: 1))
        let cancellation = try XCTUnwrap(attempts.timeout(a, token: first.token, now: 10))
        attempts.cancelAll()
        XCTAssertTrue(attempts.steps.isEmpty)
        XCTAssertNil(attempts.current(a, token: cancellation.token))
        XCTAssertNil(attempts.current(b, token: second.token))
        XCTAssertNotNil(attempts.begin(a, now: 12))
    }

    func testSuccessfulConnectHandsOffToIndependentGATTRecovery() throws {
        var attempts = BLEInitialConnectionAttempts()
        var recovery = BLEGATTRecovery()
        let id = UUID()
        let first = try XCTUnwrap(attempts.begin(id, now: 0))
        XCTAssertEqual(attempts.connected(id, now: 9), .accept)
        XCTAssertNotNil(recovery.advance(id, to: .services, now: 9))
        XCTAssertNil(attempts.timeout(id, token: first.token, now: 10))
        XCTAssertNotNil(recovery.advance(id, to: .cancelling, now: 19))
        XCTAssertNotNil(recovery.advance(id, to: .backoff, now: 20))
        XCTAssertNotNil(recovery.advance(id, to: .reconnect, now: 21))
        XCTAssertTrue(attempts.steps.isEmpty)
    }
}
