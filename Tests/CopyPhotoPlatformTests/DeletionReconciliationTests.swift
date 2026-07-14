import XCTest
@testable import CopyPhotoPlatform

final class DeletionReconciliationTests: XCTestCase {
    func testPhotoPresenceRequiresFullAccessBeforeMissingMeansAbsent() {
        let full = PhotoDeletionPresencePolicy.item(
            identifier: "asset",
            authorization: .authorized,
            isPresent: false,
            canDelete: false,
            isITunesSynced: false
        )
        let limited = PhotoDeletionPresencePolicy.item(
            identifier: "asset",
            authorization: .limited,
            isPresent: false,
            canDelete: false,
            isITunesSynced: false
        )

        XCTAssertEqual(full.presence, .absent)
        XCTAssertNil(full.detail)
        XCTAssertEqual(limited.presence, .unavailable)
        XCTAssertNotNil(limited.detail)
    }

    func testPhotoPresenceBlocksNondeletableAndITunesAssets() {
        let nondeletable = PhotoDeletionPresencePolicy.item(
            identifier: "shared",
            authorization: .authorized,
            isPresent: true,
            canDelete: false,
            isITunesSynced: false
        )
        let iTunes = PhotoDeletionPresencePolicy.item(
            identifier: "synced",
            authorization: .authorized,
            isPresent: true,
            canDelete: true,
            isITunesSynced: true
        )
        let deletable = PhotoDeletionPresencePolicy.item(
            identifier: "local",
            authorization: .limited,
            isPresent: true,
            canDelete: true,
            isITunesSynced: false
        )

        XCTAssertEqual(nondeletable.presence, .unavailable)
        XCTAssertEqual(iTunes.presence, .unavailable)
        XCTAssertEqual(deletable.presence, .present)
    }

    @MainActor
    func testConnectedDeviceRecoveryFailsClosedWithoutStableCrossSessionItemIdentity() {
        let source = ConnectedDeviceSource()
        let report = source.deletionRecoveryReconciliation(
            deviceID: "iphone-persistent-id",
            itemIdentifiers: ["fallback:1", "fallback:1", "fallback:2"]
        )

        XCTAssertEqual(report.sourceIdentity, "imagecapture:iphone-persistent-id")
        XCTAssertEqual(report.items.map(\.sourceIdentifier), ["fallback:1", "fallback:2"])
        XCTAssertTrue(report.items.allSatisfy { $0.presence == .unavailable })
        XCTAssertTrue(report.items.allSatisfy { $0.detail?.isEmpty == false })
    }
}
