import Foundation

/// Keeps the first occurrence of each source identity while preserving API
/// order. Photos albums can reference the same PHAsset more than once, and a
/// defensive ImageCapture catalog must not crash if a device repeats a file.
enum StableMediaCatalog {
    static func deduplicated<Element>(
        _ elements: [Element],
        identifier: (Element) -> String
    ) -> [Element] {
        var seen: Set<String> = []
        return elements.filter { seen.insert(identifier($0)).inserted }
    }

    /// ImageCapture's `mediaFiles` also contains audio. CopyPhoto's product
    /// scope is photos and videos, so unknown types (including sidecars) stay
    /// excluded unless their physical transfer semantics are implemented and
    /// verified separately.
    static func photosAndVideos<Element>(
        _ elements: [Element],
        uniformTypeIdentifier: (Element) -> String?,
        filename: (Element) -> String
    ) -> [Element] {
        elements.filter { element in
            switch PlatformMediaKind.from(
                uniformTypeIdentifier: uniformTypeIdentifier(element),
                filename: filename(element)
            ) {
            case .image, .video: return true
            case .unknown: return false
            }
        }
    }
}
