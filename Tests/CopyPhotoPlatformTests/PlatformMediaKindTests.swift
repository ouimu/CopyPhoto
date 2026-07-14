import Photos
import XCTest
@testable import CopyPhotoPlatform

final class PlatformMediaKindTests: XCTestCase {
    func testPhotoMediaTypesAreClassified() {
        XCTAssertEqual(PlatformMediaKind.from(photoMediaType: .image), .image)
        XCTAssertEqual(PlatformMediaKind.from(photoMediaType: .video), .video)
        XCTAssertEqual(PlatformMediaKind.from(photoMediaType: .audio), .unknown)
    }

    func testDeviceUTITakesPriority() {
        XCTAssertEqual(
            PlatformMediaKind.from(uniformTypeIdentifier: "public.jpeg", filename: "clip.mov"),
            .image
        )
        XCTAssertEqual(
            PlatformMediaKind.from(uniformTypeIdentifier: "com.apple.quicktime-movie", filename: "photo.jpg"),
            .video
        )
    }

    func testDeviceClassificationFallsBackToFilenameExtension() {
        XCTAssertEqual(
            PlatformMediaKind.from(uniformTypeIdentifier: nil, filename: "IMG_0001.HEIC"),
            .image
        )
        XCTAssertEqual(
            PlatformMediaKind.from(uniformTypeIdentifier: nil, filename: "VID_0001.MOV"),
            .video
        )
        XCTAssertEqual(
            PlatformMediaKind.from(uniformTypeIdentifier: nil, filename: "SIDECAR.AAE"),
            .unknown
        )
    }
}
