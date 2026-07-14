import XCTest
@testable import CopyPhotoPlatform

final class DeviceSessionOpenReadinessTests: XCTestCase {
    func testNormalOpenIsAcceptedExactlyOnce() {
        var readiness = DeviceSessionOpenReadiness()
        XCTAssertTrue(readiness.begin())
        XCTAssertEqual(readiness.receiveOpenSuccess(), .accept)
        XCTAssertEqual(readiness.state, .opened)
        XCTAssertEqual(readiness.receiveOpenSuccess(), .closeLateSession)
    }

    func testLateSuccessAfterCancellationOrTimeoutMustClose() {
        var readiness = DeviceSessionOpenReadiness()
        XCTAssertTrue(readiness.begin())
        readiness.abandon()
        XCTAssertEqual(readiness.receiveOpenSuccess(), .closeLateSession)
        XCTAssertFalse(readiness.begin())
    }

    func testConfirmedCloseAllowsCleanReuse() {
        var readiness = DeviceSessionOpenReadiness()
        XCTAssertTrue(readiness.begin())
        readiness.abandon()
        readiness.didClose()
        XCTAssertTrue(readiness.begin())
    }

    func testOpenWatchdogIsBounded() {
        XCTAssertEqual(DeviceSessionOpenReadiness.timeout, 120)
        XCTAssertGreaterThan(DeviceSessionOpenReadiness.timeout, 33)
    }

    func testTransientFailureAllowsOnlyOneRetryAfterAccessClears() {
        var readiness = DeviceSessionOpenReadiness()
        XCTAssertTrue(readiness.begin())
        XCTAssertFalse(readiness.shouldRetryAfterTransientFailure(accessRestricted: true, hasOpenSession: false))
        XCTAssertTrue(readiness.shouldRetryAfterTransientFailure(accessRestricted: false, hasOpenSession: false))
        XCTAssertFalse(readiness.shouldRetryAfterTransientFailure(accessRestricted: false, hasOpenSession: false))
    }

    func testNeverRetriesWhenSessionIsAlreadyOpen() {
        var readiness = DeviceSessionOpenReadiness()
        XCTAssertTrue(readiness.begin())
        XCTAssertFalse(readiness.shouldRetryAfterTransientFailure(accessRestricted: false, hasOpenSession: true))
    }
}
