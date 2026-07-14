import Foundation

/// Source-independent metadata used to preview and select assets before a
/// transfer. Source adapters retain the source object and map it to this value.
public struct ScannedAssetCandidate: Identifiable, Equatable, Hashable, Sendable {
    public enum MediaKind: String, Codable, CaseIterable, Sendable {
        case photo
        case video
    }

    /// A stable identifier within the selected source (for example a PhotoKit
    /// local identifier or an ImageCaptureCore device/file identifier).
    public let id: String
    public let filename: String
    public let mediaKind: MediaKind
    public let creationDate: Date?

    public init(
        id: String,
        filename: String,
        mediaKind: MediaKind,
        creationDate: Date?
    ) {
        self.id = id
        self.filename = filename
        self.mediaKind = mediaKind
        self.creationDate = creationDate
    }
}

public enum AssetMediaFilter: String, Codable, CaseIterable, Sendable {
    case none
    case all
    case photos
    case videos
}

/// Filters are intersected. `selectedAssetIDs == nil` means every asset that
/// passes the media/date filters; a non-nil set is an explicit user selection.
/// This distinction allows an explicitly empty selection without changing the
/// default of transferring all accessible assets.
public struct AssetSelection: Equatable, Sendable {
    public var mediaFilter: AssetMediaFilter
    public var dateRange: ClosedRange<Date>?
    public var selectedAssetIDs: Set<String>?

    public init(
        mediaFilter: AssetMediaFilter = .all,
        dateRange: ClosedRange<Date>? = nil,
        selectedAssetIDs: Set<String>? = nil
    ) {
        self.mediaFilter = mediaFilter
        self.dateRange = dateRange
        self.selectedAssetIDs = selectedAssetIDs
    }

    public static let allAccessible = AssetSelection()

    public func includes(_ asset: ScannedAssetCandidate) -> Bool {
        if let selectedAssetIDs, !selectedAssetIDs.contains(asset.id) {
            return false
        }

        switch mediaFilter {
        case .none:
            return false
        case .all:
            break
        case .photos where asset.mediaKind != .photo:
            return false
        case .videos where asset.mediaKind != .video:
            return false
        case .photos, .videos:
            break
        }

        if let dateRange {
            guard let creationDate = asset.creationDate,
                  dateRange.contains(creationDate) else {
                return false
            }
        }

        return true
    }

    /// Preserves the source scan order so selection does not unexpectedly
    /// change transfer ordering.
    public func apply(to assets: [ScannedAssetCandidate]) -> [ScannedAssetCandidate] {
        assets.filter(includes)
    }
}
