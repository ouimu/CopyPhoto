import CopyPhotoCore
import Foundation
@preconcurrency import Photos

/// The authorization states relevant to reading and changing the photo library.
public enum PhotoLibraryAuthorization: Sendable, Equatable {
    case notDetermined
    case restricted
    case denied
    case limited
    case authorized
    case unknown
}

/// A lightweight, Sendable description of a Photos asset.
public struct PhotoLibraryAsset: Sendable, Equatable, Identifiable {
    public let id: String
    public let mediaType: PHAssetMediaType
    public let creationDate: Date?
    public let resources: [PhotoLibraryResource]

    fileprivate init(asset: PHAsset) {
        id = asset.localIdentifier
        mediaType = asset.mediaType
        creationDate = asset.creationDate
        resources = PHAssetResource.assetResources(for: asset).map {
            PhotoLibraryResource(assetIdentifier: asset.localIdentifier, resource: $0)
        }
    }
}

/// An underlying PhotoKit resource. A single asset can contain multiple
/// resources (for example, RAW + JPEG or the still + video parts of a Live Photo).
public final class PhotoLibraryResource: @unchecked Sendable, StagedResource, Identifiable, Equatable {
    public let id: String
    public let assetIdentifier: String
    public let originalFilename: String
    public let resourceType: PHAssetResourceType

    private let resource: PHAssetResource
    private let manager: PHAssetResourceManager

    fileprivate init(
        assetIdentifier: String,
        resource: PHAssetResource,
        manager: PHAssetResourceManager = .default()
    ) {
        self.assetIdentifier = assetIdentifier
        self.resource = resource
        self.manager = manager
        originalFilename = resource.originalFilename
        resourceType = resource.type
        id = "\(assetIdentifier)|\(resource.type.rawValue)|\(resource.originalFilename)"
    }

    public static func == (lhs: PhotoLibraryResource, rhs: PhotoLibraryResource) -> Bool {
        lhs.id == rhs.id
    }

    /// Writes the unmodified underlying resource. Cloud-only data is downloaded
    /// by Photos because network access is explicitly enabled.
    public func write(to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.writeData(for: resource, toFile: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

/// PhotoKit-backed access to the user's System Photo Library.
///
/// The host app must include `NSPhotoLibraryUsageDescription`, request the
/// Photos Library entitlement, and call `requestReadWriteAuthorization()` as a
/// direct consequence of a user action before fetching or deleting assets.
public struct PhotoLibrarySource: Sendable {
    public init() {}

    public func authorizationStatus() -> PhotoLibraryAuthorization {
        Self.map(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    @MainActor
    public func requestReadWriteAuthorization() async -> PhotoLibraryAuthorization {
        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
        return Self.map(status)
    }

    /// Fetches image and video assets, optionally limited to local identifiers.
    /// Passing an empty identifier list intentionally returns no assets; passing
    /// `nil` fetches the accessible library.
    public func fetchAssets(localIdentifiers: [String]? = nil) async -> [PhotoLibraryAsset] {
        let result: PHFetchResult<PHAsset>
        if let localIdentifiers {
            guard !localIdentifiers.isEmpty else { return [] }
            result = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        } else {
            let options = PHFetchOptions()
            // PHAsset.fetchAssets(with:) is library-wide rather than
            // album/folder-scoped. Explicitly include the sources that its
            // default omits, plus hidden and non-key burst members, so assets
            // remain discoverable regardless of collection nesting.
            options.includeAssetSourceTypes = [
                .typeUserLibrary,
                .typeCloudShared,
                .typeiTunesSynced
            ]
            options.includeHiddenAssets = true
            options.includeAllBurstAssets = true
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            result = PHAsset.fetchAssets(with: options)
        }

        var fetchedAssets: [PHAsset] = []
        fetchedAssets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            fetchedAssets.append(asset)
        }
        return StableMediaCatalog.deduplicated(
            fetchedAssets,
            identifier: \PHAsset.localIdentifier
        ).map(PhotoLibraryAsset.init(asset:))
    }

    /// Reconciles deletion targets without exporting or mutating media. A
    /// missing identifier is authoritative only with Full Photos access;
    /// Limited access can hide an asset and therefore reports it unavailable.
    public func reconcileDeletionPresence(
        localIdentifiers: [String],
        observedAt: Date = Date()
    ) -> TransferJournalSourceReconciliation {
        let identifiers = StableMediaCatalog.deduplicated(localIdentifiers, identifier: \.self)
        let status = authorizationStatus()
        guard status == .authorized || status == .limited else {
            return TransferJournalSourceReconciliation(
                sourceIdentity: "photokit:system-photo-library",
                observedAt: observedAt,
                items: identifiers.map {
                    TransferJournalSourcePresenceItem(
                        sourceIdentifier: $0,
                        presence: .unavailable,
                        detail: "Photos read-write authorization is not available"
                    )
                }
            )
        }

        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetsByID: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in assetsByID[asset.localIdentifier] = asset }
        let items = identifiers.map { identifier -> TransferJournalSourcePresenceItem in
            let asset = assetsByID[identifier]
            return PhotoDeletionPresencePolicy.item(
                identifier: identifier,
                authorization: status,
                isPresent: asset != nil,
                canDelete: asset?.canPerform(.delete) == true,
                isITunesSynced: asset?.sourceType.contains(.typeiTunesSynced) == true
            )
        }
        return TransferJournalSourceReconciliation(
            sourceIdentity: "photokit:system-photo-library",
            observedAt: observedAt,
            items: items
        )
    }

    /// Deletes whole Photos assets, not individual underlying resources.
    /// With iCloud Photos this change propagates to iCloud and synced devices.
    public func deleteAssets(localIdentifiers: [String]) async throws {
        guard !localIdentifiers.isEmpty else { return }
        let status = authorizationStatus()
        guard status == .authorized || status == .limited else {
            throw PhotoLibrarySourceError.readWriteAuthorizationRequired
        }

        let assets = PHAsset.fetchAssets(
            withLocalIdentifiers: localIdentifiers,
            options: nil
        )
        guard assets.count == localIdentifiers.count else {
            throw PhotoLibrarySourceError.assetsUnavailable(
                requested: localIdentifiers.count,
                found: assets.count
            )
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibrarySourceError.changeRejected)
                }
            }
        }
    }

    private static func map(_ status: PHAuthorizationStatus) -> PhotoLibraryAuthorization {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .limited: return .limited
        case .authorized: return .authorized
        @unknown default: return .unknown
        }
    }
}

enum PhotoDeletionPresencePolicy {
    static func item(
        identifier: String,
        authorization: PhotoLibraryAuthorization,
        isPresent: Bool,
        canDelete: Bool,
        isITunesSynced: Bool
    ) -> TransferJournalSourcePresenceItem {
        guard authorization == .authorized || authorization == .limited else {
            return TransferJournalSourcePresenceItem(
                sourceIdentifier: identifier,
                presence: .unavailable,
                detail: "Photos read-write authorization is not available"
            )
        }
        guard isPresent else {
            return authorization == .authorized
                ? TransferJournalSourcePresenceItem(
                    sourceIdentifier: identifier,
                    presence: .absent
                )
                : TransferJournalSourcePresenceItem(
                    sourceIdentifier: identifier,
                    presence: .unavailable,
                    detail: "Limited Photos access cannot prove that a missing asset was deleted"
                )
        }
        guard canDelete, !isITunesSynced else {
            return TransferJournalSourcePresenceItem(
                sourceIdentifier: identifier,
                presence: .unavailable,
                detail: "PhotoKit reports that this asset cannot be deleted"
            )
        }
        return TransferJournalSourcePresenceItem(
            sourceIdentifier: identifier,
            presence: .present
        )
    }
}

public enum PhotoLibrarySourceError: Error, Sendable, Equatable {
    case readWriteAuthorizationRequired
    case assetsUnavailable(requested: Int, found: Int)
    case changeRejected
}
