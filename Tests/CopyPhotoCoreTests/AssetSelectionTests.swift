import XCTest
@testable import CopyPhotoCore

final class AssetSelectionTests: XCTestCase {
    func testNoMediaTypesSelectsNothing() {
        let selection = AssetSelection(mediaFilter: .none)
        XCTAssertFalse(selection.includes(candidate("photo", .photo, nil)))
        XCTAssertFalse(selection.includes(candidate("video", .video, nil)))
    }
    private let day1 = Date(timeIntervalSince1970: 100)
    private let day2 = Date(timeIntervalSince1970: 200)
    private let day3 = Date(timeIntervalSince1970: 300)

    func testDefaultIncludesAllAccessibleAssetsIncludingUnknownDates() {
        let assets = [
            candidate("photo", .photo, day1),
            candidate("video", .video, nil)
        ]

        XCTAssertEqual(AssetSelection.allAccessible.apply(to: assets), assets)
    }

    func testMediaFiltersPhotosAndVideos() {
        let assets = [
            candidate("p1", .photo, day1),
            candidate("v1", .video, day2),
            candidate("p2", .photo, day3)
        ]

        XCTAssertEqual(
            AssetSelection(mediaFilter: .photos).apply(to: assets).map(\.id),
            ["p1", "p2"]
        )
        XCTAssertEqual(
            AssetSelection(mediaFilter: .videos).apply(to: assets).map(\.id),
            ["v1"]
        )
    }

    func testDateRangeIsInclusiveAndExcludesAssetsWithUnknownDate() {
        let assets = [
            candidate("before", .photo, day1),
            candidate("lower", .photo, day2),
            candidate("upper", .video, day3),
            candidate("unknown", .photo, nil)
        ]

        let selection = AssetSelection(dateRange: day2...day3)
        XCTAssertEqual(selection.apply(to: assets).map(\.id), ["lower", "upper"])
    }

    func testExplicitIDsSelectIndividualsAndPreserveScanOrder() {
        let assets = [
            candidate("first", .photo, day1),
            candidate("second", .video, day2),
            candidate("third", .photo, day3)
        ]
        let selection = AssetSelection(selectedAssetIDs: ["third", "first"])

        XCTAssertEqual(selection.apply(to: assets).map(\.id), ["first", "third"])
    }

    func testExplicitEmptySelectionSelectsNothing() {
        let assets = [candidate("photo", .photo, day1)]

        XCTAssertTrue(AssetSelection(selectedAssetIDs: []).apply(to: assets).isEmpty)
    }

    func testAllFiltersAreIntersected() {
        let assets = [
            candidate("wanted", .photo, day2),
            candidate("wrong-media", .video, day2),
            candidate("wrong-date", .photo, day1),
            candidate("not-selected", .photo, day2)
        ]
        let selection = AssetSelection(
            mediaFilter: .photos,
            dateRange: day2...day3,
            selectedAssetIDs: ["wanted", "wrong-media", "wrong-date"]
        )

        XCTAssertEqual(selection.apply(to: assets).map(\.id), ["wanted"])
    }

    private func candidate(
        _ id: String,
        _ mediaKind: ScannedAssetCandidate.MediaKind,
        _ date: Date?
    ) -> ScannedAssetCandidate {
        ScannedAssetCandidate(
            id: id,
            filename: "\(id).asset",
            mediaKind: mediaKind,
            creationDate: date
        )
    }
}
