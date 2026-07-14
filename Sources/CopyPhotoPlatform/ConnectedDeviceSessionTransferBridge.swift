import CopyPhotoCore
import Foundation

/// Bridges one ImageCaptureCore session item into TransferEngine's staging
/// contract. The session always downloads with delete-after-download disabled.
public struct ConnectedDeviceSessionResource: @unchecked Sendable, StagedResource {
    public let itemID: String
    private let session: ConnectedDeviceSession

    @MainActor
    public init(itemID: String, session: ConnectedDeviceSession) {
        self.itemID = itemID
        self.session = session
    }

    public func write(to url: URL) async throws {
        let downloadedURL = try await session.download(
            itemID: itemID,
            to: url.deletingLastPathComponent(),
            filename: url.lastPathComponent
        )

        // ImageCaptureCore reports the authoritative saved filename. A unique
        // staging name should normally be preserved; normalize defensively if a
        // device module chose another name so TransferEngine can verify `url`.
        guard downloadedURL.standardizedFileURL != url.standardizedFileURL else { return }
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        try files.moveItem(at: downloadedURL, to: url)
    }
}

@MainActor
extension ConnectedDeviceSession {
    /// Creates the coordinator model for a catalog item. The current session
    /// exposes one primary resource per item because sidecar downloading is
    /// deliberately disabled; future catalog grouping can add paired resources.
    public func transferAsset(
        for item: ConnectedDeviceMediaItem,
        deviceIdentifier: String
    ) -> ConnectedDeviceTransferAsset {
        let writer = ConnectedDeviceSessionResource(itemID: item.id, session: self)
        return ConnectedDeviceTransferAsset(
            deviceIdentifier: deviceIdentifier,
            sourceIdentifier: item.id,
            resources: [
                ConnectedDeviceTransferResource(
                    sourceIdentifier: item.id,
                    originalFilename: item.name,
                    expectedByteCount: item.byteCount >= 0 ? UInt64(item.byteCount) : nil,
                    writer: writer
                )
            ]
        )
    }
}

@MainActor
extension ConnectedDeviceSession: ConnectedDeviceDeleting {
    public func deleteItems(
        deviceIdentifier: String,
        sourceIdentifiers: [String]
    ) async throws -> ConnectedDeviceDeleteReport {
        let requested = Set(sourceIdentifiers)
        let report = try await deleteVerifiedItems(itemIDs: requested)
        return report
    }
}
