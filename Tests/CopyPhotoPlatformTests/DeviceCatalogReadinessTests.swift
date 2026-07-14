import XCTest
@testable import CopyPhotoPlatform

final class DeviceCatalogReadinessTests: XCTestCase {
    func testLargeCatalogTimeoutAllowsObservedThreeMinutePreflight() {
        XCTAssertEqual(DeviceCatalogReadiness.largeCatalogTimeout, 600)
        XCTAssertGreaterThan(DeviceCatalogReadiness.largeCatalogTimeout, 188)
        XCTAssertGreaterThan(DeviceCatalogReadiness.incompleteStallTimeout, 188)
    }
    func testAlreadyCompletePercentIsReadyWithoutCallback() {
        XCTAssertTrue(DeviceCatalogReadiness().isReady(percentCompleted: 100))
        XCTAssertTrue(DeviceCatalogReadiness().isReady(percentCompleted: 135))
    }

    func testZeroAndUnknownProgressWaitForBoundedCaller() {
        XCTAssertFalse(DeviceCatalogReadiness().isReady(percentCompleted: 0))
        XCTAssertFalse(DeviceCatalogReadiness().isReady(percentCompleted: -1))
        XCTAssertFalse(DeviceCatalogReadiness().isReady(percentCompleted: 99))
    }

    func testEarlyCallbackCannotBeLost() {
        var readiness = DeviceCatalogReadiness()
        readiness.receivedCompleteCatalog()

        XCTAssertTrue(readiness.isReady(percentCompleted: 0))
    }

    func testPrematureReadyWaitsForMediaFileCountToStabilize() {
        var readiness = DeviceCatalogReadiness()
        readiness.receivedCompleteCatalog()
        let start = Date(timeIntervalSince1970: 1_000)

        XCTAssertFalse(readiness.isStableComplete(percentCompleted: 100, mediaFileCount: 4_541, now: start))
        XCTAssertFalse(readiness.isStableComplete(percentCompleted: 100, mediaFileCount: 69_527, now: start.addingTimeInterval(6)))
        XCTAssertFalse(readiness.isStableComplete(percentCompleted: 100, mediaFileCount: 69_527, now: start.addingTimeInterval(15)))
        XCTAssertTrue(readiness.isStableComplete(percentCompleted: 100, mediaFileCount: 69_527, now: start.addingTimeInterval(16)))
    }

    func testIncompleteCatalogStallsOnlyWhenPercentAndCountStopChanging() {
        var readiness = DeviceCatalogReadiness()
        let start = Date(timeIntervalSince1970: 2_000)

        XCTAssertFalse(readiness.hasStalledBeforeReady(percentCompleted: 12, mediaFileCount: 10, now: start))
        XCTAssertFalse(readiness.hasStalledBeforeReady(percentCompleted: 12, mediaFileCount: 11, now: start.addingTimeInterval(120)))
        XCTAssertFalse(readiness.hasStalledBeforeReady(percentCompleted: 13, mediaFileCount: 11, now: start.addingTimeInterval(240)))
        XCTAssertFalse(readiness.hasStalledBeforeReady(
            percentCompleted: 13,
            mediaFileCount: 11,
            now: start.addingTimeInterval(240 + DeviceCatalogReadiness.incompleteStallTimeout - 1)
        ))
        XCTAssertTrue(readiness.hasStalledBeforeReady(
            percentCompleted: 13,
            mediaFileCount: 11,
            now: start.addingTimeInterval(240 + DeviceCatalogReadiness.incompleteStallTimeout)
        ))
    }

    func testReadyCatalogNeverUsesIncompleteStallWatchdog() {
        var readiness = DeviceCatalogReadiness()
        let start = Date(timeIntervalSince1970: 3_000)

        XCTAssertFalse(readiness.hasStalledBeforeReady(percentCompleted: 100, mediaFileCount: 42, now: start))
        XCTAssertFalse(readiness.hasStalledBeforeReady(
            percentCompleted: 100,
            mediaFileCount: 42,
            now: start.addingTimeInterval(DeviceCatalogReadiness.incompleteStallTimeout + 30)
        ))
    }
}
