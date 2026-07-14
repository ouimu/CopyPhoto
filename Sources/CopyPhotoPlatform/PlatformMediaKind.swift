import Foundation
import Photos
import UniformTypeIdentifiers

/// A framework-neutral media classification used by filtering and selection UI.
///
/// Keep `unknown` explicit: connected cameras can expose sidecars or proprietary
/// formats whose UTI is absent or not registered on the Mac.
public enum PlatformMediaKind: String, CaseIterable, Sendable, Equatable {
    case image
    case video
    case unknown

    static func from(photoMediaType: PHAssetMediaType) -> Self {
        switch photoMediaType {
        case .image: return .image
        case .video: return .video
        default: return .unknown
        }
    }

    static func from(uniformTypeIdentifier: String?, filename: String) -> Self {
        if let uniformTypeIdentifier {
            let normalizedIdentifier = uniformTypeIdentifier.lowercased()
            if knownImageTypeIdentifiers.contains(normalizedIdentifier) { return .image }
            if knownVideoTypeIdentifiers.contains(normalizedIdentifier) { return .video }
        }
        if let uniformTypeIdentifier,
           let type = UTType(uniformTypeIdentifier) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        }

        // Some ImageCaptureCore devices omit the UTI. Filename inference is a
        // safe display/filter fallback only; transfer behavior remains unchanged.
        let filenameExtension = (filename as NSString).pathExtension.lowercased()
        if knownImageExtensions.contains(filenameExtension) { return .image }
        if knownVideoExtensions.contains(filenameExtension) { return .video }
        if let type = UTType(filenameExtension: filenameExtension) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        }
        return .unknown
    }

    private static let knownImageTypeIdentifiers: Set<String> = [
        "public.image", "public.jpeg", "public.jpeg-2000", "public.png",
        "public.heic", "public.heif", "public.tiff", "com.compuserve.gif",
        "com.apple.icns", "com.microsoft.bmp", "public.camera-raw-image"
    ]

    private static let knownVideoTypeIdentifiers: Set<String> = [
        "public.movie", "public.video", "public.mpeg", "public.mpeg-4",
        "com.apple.quicktime-movie", "public.avi", "public.3gpp", "public.3gpp2"
    ]

    private static let knownImageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "png", "gif", "tif", "tiff",
        "bmp", "jp2", "dng", "raw", "arw", "cr2", "cr3", "nef", "orf", "raf", "rw2"
    ]

    private static let knownVideoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mpg", "mpeg", "3gp", "3g2", "mts", "m2ts"
    ]
}

public extension PhotoLibraryAsset {
    var mediaKind: PlatformMediaKind {
        .from(photoMediaType: mediaType)
    }
}

public extension ConnectedDeviceMediaItem {
    var mediaKind: PlatformMediaKind {
        .from(uniformTypeIdentifier: uniformTypeIdentifier, filename: name)
    }
}
