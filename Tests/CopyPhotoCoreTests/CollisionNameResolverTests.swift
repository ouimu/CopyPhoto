import XCTest
@testable import CopyPhotoCore

final class CollisionNameResolverTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testReturnsOriginalWhenThereIsNoCollision() throws {
        let result = try CollisionNameResolver().destination(
            for: "IMG_0001.HEIC", in: directory, strategy: .sequence
        )
        XCTAssertEqual(result.lastPathComponent, "IMG_0001.HEIC")
    }

    func testSequenceSkipsOccupiedNamesCaseInsensitivelyAndPreservesExtension() throws {
        try Data([1]).write(to: directory.appendingPathComponent("img_0001.heic"))
        try Data([1]).write(to: directory.appendingPathComponent("IMG_0001-2.HEIC"))
        let result = try CollisionNameResolver().destination(
            for: "IMG_0001.HEIC", in: directory, strategy: .sequence
        )
        XCTAssertEqual(result.lastPathComponent, "IMG_0001-3.HEIC")
    }

    func testTimestampIsUTCDeterministicAndAddsSequenceWhenOccupied() throws {
        try Data([1]).write(to: directory.appendingPathComponent("clip.mov"))
        try Data([1]).write(to: directory.appendingPathComponent("clip-20231114-221320.mov"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let result = try CollisionNameResolver().destination(
            for: "clip.mov", in: directory, strategy: .timestamp(date)
        )
        XCTAssertEqual(result.lastPathComponent, "clip-20231114-221320-2.mov")
    }

    func testSourceIdentifierIsStableSanitizedAndHandlesFurtherCollision() throws {
        try Data([1]).write(to: directory.appendingPathComponent("photo.jpg"))
        try Data([1]).write(to: directory.appendingPathComponent("photo-device-ABC-12.jpg"))
        let resolver = CollisionNameResolver()
        let first = try resolver.destination(
            for: "photo.jpg", in: directory, strategy: .sourceIdentifier("device:ABC/12")
        )
        let second = try resolver.destination(
            for: "photo.jpg", in: directory, strategy: .sourceIdentifier("device:ABC/12")
        )
        XCTAssertEqual(first.lastPathComponent, "photo-device-ABC-12-2.jpg")
        XCTAssertEqual(second, first)
    }

    func testSanitizesUntrustedFilenameAndPreservesFinalExtension() throws {
        try Data([1]).write(to: directory.appendingPathComponent("evil_name.JPG"))
        let result = try CollisionNameResolver().destination(
            for: "../evil:name.JPG", in: directory, strategy: .sequence
        )
        XCTAssertEqual(result.lastPathComponent, "evil_name-2.JPG")
        XCTAssertEqual(result.deletingLastPathComponent(), directory)
    }

    func testNamesWithoutExtensionRemainWithoutExtension() throws {
        try Data([1]).write(to: directory.appendingPathComponent("RAW"))
        let result = try CollisionNameResolver().destination(
            for: "RAW", in: directory, strategy: .sequence
        )
        XCTAssertEqual(result.lastPathComponent, "RAW-2")
    }
}
