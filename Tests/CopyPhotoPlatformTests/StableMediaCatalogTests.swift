import XCTest
@testable import CopyPhotoPlatform

final class StableMediaCatalogTests: XCTestCase {
    private struct Reference: Equatable {
        let id: String
        let collectionPath: String
    }

    private struct DeviceFile: Equatable {
        let name: String
        let uti: String?
    }

    func testNestedPhotoCollectionReferencesAreIncludedOnceByAssetIdentity() {
        // Models a library-wide PhotoKit result where the same asset is
        // referenced by albums at multiple nested collection paths.
        let references = [
            Reference(id: "asset-a", collectionPath: "Library"),
            Reference(id: "asset-b", collectionPath: "Trips/Thailand/2026"),
            Reference(id: "asset-a", collectionPath: "Favorites"),
            Reference(id: "asset-c", collectionPath: "Family/Shared")
        ]

        let result = StableMediaCatalog.deduplicated(references, identifier: \Reference.id)

        XCTAssertEqual(result.map(\.id), ["asset-a", "asset-b", "asset-c"])
        XCTAssertEqual(result[1].collectionPath, "Trips/Thailand/2026")
    }

    func testFlatDeviceMediaFilesKeepsNestedFolderFilesAndDeduplicatesRepeatedReferences() {
        // ICCameraDevice.mediaFiles is already folder-independent. This models
        // nested DCIM files plus a repeated reference reported by a device.
        let references = [
            Reference(id: "DCIM/100APPLE/IMG_1.HEIC", collectionPath: "DCIM/100APPLE"),
            Reference(id: "DCIM/101APPLE/IMG_2.MOV", collectionPath: "DCIM/101APPLE"),
            Reference(id: "DCIM/100APPLE/IMG_1.HEIC", collectionPath: "device duplicate")
        ]

        let result = StableMediaCatalog.deduplicated(references, identifier: \Reference.id)

        XCTAssertEqual(
            result.map(\.id),
            ["DCIM/100APPLE/IMG_1.HEIC", "DCIM/101APPLE/IMG_2.MOV"]
        )
    }


    func testDeviceCatalogIncludesPhotosVideosAndRAWButExcludesAudioAndSidecars() {
        let files = [
            DeviceFile(name: "IMG_1.HEIC", uti: "public.heic"),
            DeviceFile(name: "IMG_1.AAE", uti: nil),
            DeviceFile(name: "VOICE_1.M4A", uti: "public.mpeg-4-audio"),
            DeviceFile(name: "RAW_1.CR3", uti: nil),
            DeviceFile(name: "CLIP_1.MOV", uti: "com.apple.quicktime-movie"),
            DeviceFile(name: "UNKNOWN.BIN", uti: nil)
        ]

        let result = StableMediaCatalog.photosAndVideos(
            files,
            uniformTypeIdentifier: \DeviceFile.uti,
            filename: \DeviceFile.name
        )

        XCTAssertEqual(result.map(\.name), ["IMG_1.HEIC", "RAW_1.CR3", "CLIP_1.MOV"])
    }
}
