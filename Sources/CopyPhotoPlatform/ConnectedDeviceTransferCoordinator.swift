import CopyPhotoCore
import Foundation

/// One downloadable component exposed by the connected-device adapter.
/// Sidecars and paired RAW files should be separate resources in the same asset.
public struct ConnectedDeviceTransferResource: Sendable {
    public let sourceIdentifier: String
    public let originalFilename: String
    public let expectedByteCount: UInt64?
    public let expectedSHA256: String?
    private let writer: any StagedResource

    public init(
        sourceIdentifier: String,
        originalFilename: String,
        expectedByteCount: UInt64? = nil,
        expectedSHA256: String? = nil,
        writer: any StagedResource
    ) {
        self.sourceIdentifier = sourceIdentifier
        self.originalFilename = originalFilename
        self.expectedByteCount = expectedByteCount
        self.expectedSHA256 = expectedSHA256
        self.writer = writer
    }

    fileprivate func write(to url: URL) async throws {
        try await writer.write(to: url)
    }
}

/// A logical device item and all components that must be copied before its
/// source can safely be deleted (for example JPEG + paired RAW + XMP sidecars).
public struct ConnectedDeviceTransferAsset: Sendable {
    public let deviceIdentifier: String
    public let sourceIdentifier: String
    public let resources: [ConnectedDeviceTransferResource]

    public init(
        deviceIdentifier: String,
        sourceIdentifier: String,
        resources: [ConnectedDeviceTransferResource]
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.sourceIdentifier = sourceIdentifier
        self.resources = resources
    }
}

/// Implement this in the ImageCaptureCore session adapter by retaining a map
/// from stable identifiers to current `ICCameraItem` instances and calling
/// `requestDeleteFiles(_:deleteFailed:completion:)`.
public protocol ConnectedDeviceDeleting: Sendable {
    func deleteItems(
        deviceIdentifier: String,
        sourceIdentifiers: [String]
    ) async throws -> ConnectedDeviceDeleteReport
}

public enum ConnectedDeviceDeletionResult: Sendable, Equatable {
    case notRequested
    case deleted
    case failed(String)
}

public enum ConnectedDeviceTransferDisposition: Sendable, Equatable {
    case transferred
    case skipped
}

public struct ConnectedDeviceTransferResult: Sendable, Equatable {
    public let deviceIdentifier: String
    public let sourceIdentifier: String
    public let journalEntryID: UUID?
    public let disposition: ConnectedDeviceTransferDisposition
    public let resourceOutcomes: [TransferOutcome]
    /// Exact destination URLs whose bytes were published and verified.
    public let verifiedDestinations: [URL]
    public let deletion: ConnectedDeviceDeletionResult

    public init(
        deviceIdentifier: String,
        sourceIdentifier: String,
        journalEntryID: UUID?,
        disposition: ConnectedDeviceTransferDisposition,
        resourceOutcomes: [TransferOutcome],
        verifiedDestinations: [URL] = [],
        deletion: ConnectedDeviceDeletionResult
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.sourceIdentifier = sourceIdentifier
        self.journalEntryID = journalEntryID
        self.disposition = disposition
        self.resourceOutcomes = resourceOutcomes
        self.verifiedDestinations = verifiedDestinations
        self.deletion = deletion
    }
}

public enum ConnectedDeviceTransferCoordinatorError: Error, Sendable, Equatable {
    case assetHasNoResources(String)
    case destinationIsNotDirectory(URL)
}

/// Applies the same publish-before-delete invariant as the Photos coordinator,
/// but delegates deletion to the active ImageCaptureCore device session.
public struct ConnectedDeviceTransferCoordinator {
    private let deleter: any ConnectedDeviceDeleting
    private let engine: TransferEngine
    private let journal: TransferJournal

    public init(
        deleter: any ConnectedDeviceDeleting,
        engine: TransferEngine = TransferEngine(),
        journal: TransferJournal
    ) {
        self.deleter = deleter
        self.engine = engine
        self.journal = journal
    }

    public func transfer(
        assets: [ConnectedDeviceTransferAsset],
        to destinationDirectory: URL,
        policy: CollisionPolicy,
        mode: TransferMode,
        renameStrategy: CollisionRenameStrategy? = nil
    ) async throws -> [ConnectedDeviceTransferResult] {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: destinationDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ConnectedDeviceTransferCoordinatorError.destinationIsNotDirectory(destinationDirectory)
        }

        var results: [ConnectedDeviceTransferResult] = []
        results.reserveCapacity(assets.count)
        for asset in assets {
            try Task.checkCancellation()
            results.append(
                try await transfer(
                    asset: asset,
                    to: destinationDirectory,
                    policy: policy,
                    mode: mode,
                    renameStrategy: renameStrategy
                )
            )
        }
        return results
    }

    public func transfer(
        asset: ConnectedDeviceTransferAsset,
        to destinationDirectory: URL,
        policy: CollisionPolicy,
        mode: TransferMode,
        renameStrategy: CollisionRenameStrategy? = nil
    ) async throws -> ConnectedDeviceTransferResult {
        let files = FileManager.default
        guard !asset.resources.isEmpty else {
            throw ConnectedDeviceTransferCoordinatorError.assetHasNoResources(asset.sourceIdentifier)
        }

        let destinations = try plannedDestinations(
            for: asset.resources, in: destinationDirectory, renameStrategy: renameStrategy
        )
        if policy == .skip,
           destinations.contains(where: { files.fileExists(atPath: $0.path) }) {
            return result(for: asset, disposition: .skipped)
        }

        let manifestIdentifiers = asset.resources.enumerated().map { index, resource in
            "\(resource.sourceIdentifier)|resource:\(index)"
        }

        let entry = TransferJournalEntry(
            sourceIdentifier: journalSourceIdentifier(for: asset),
            destination: destinationDirectory,
            mode: mode,
            resources: zip(zip(asset.resources, destinations), manifestIdentifiers).map { pair, identifier in
                let (resource, destination) = pair
                return TransferJournalResource(
                    sourceIdentifier: identifier,
                    originalFilename: resource.originalFilename,
                    plannedDestination: destination,
                    expectedByteCount: resource.expectedByteCount,
                    expectedSHA256: resource.expectedSHA256
                )
            },
            deletionIdentifiers: StableMediaCatalog.deduplicated(
                asset.resources.map(\.sourceIdentifier),
                identifier: \.self
            )
        )
        try await journal.add(entry)

        var outcomes: [TransferOutcome] = []
        var verifiedDestinations: [URL] = []
        outcomes.reserveCapacity(asset.resources.count)
        for ((resource, destination), manifestIdentifier) in zip(
            zip(asset.resources, destinations), manifestIdentifiers
        ) {
            try Task.checkCancellation()
            let bridge = DeviceStagedResource(resource: resource)
            let verified = try await engine.transferVerified(bridge, to: destination, policy: policy)
            try Task.checkCancellation()
            guard verified.outcome != .skipped else {
                return ConnectedDeviceTransferResult(
                    deviceIdentifier: asset.deviceIdentifier,
                    sourceIdentifier: asset.sourceIdentifier,
                    journalEntryID: entry.id,
                    disposition: .skipped,
                    resourceOutcomes: outcomes,
                    verifiedDestinations: verifiedDestinations,
                    deletion: .notRequested
                )
            }
            try await journal.recordPublishedResource(
                id: entry.id,
                sourceIdentifier: manifestIdentifier,
                finalDestination: destination,
                verification: verified
            )
            outcomes.append(verified.outcome)
            verifiedDestinations.append(destination)
        }

        try await journal.transition(id: entry.id, to: .staged)
        try await journal.transition(id: entry.id, to: .finalized)

        guard mode == .move else {
            return ConnectedDeviceTransferResult(
                deviceIdentifier: asset.deviceIdentifier,
                sourceIdentifier: asset.sourceIdentifier,
                journalEntryID: entry.id,
                disposition: .transferred,
                resourceOutcomes: outcomes,
                verifiedDestinations: verifiedDestinations,
                deletion: .notRequested
            )
        }

        try Task.checkCancellation()
        let requestedEntry = try await journal.transition(id: entry.id, to: .deleteRequested)
        guard let attemptID = requestedEntry.deletionAttempts.last?.id else {
            throw TransferJournalError.emptyDeletionAttempt
        }
        let requestedIdentifiers = requestedEntry.deletionAttempts.last?.requestedIdentifiers ?? []
        let platformReport: ConnectedDeviceDeleteReport
        do {
            platformReport = try await deleter.deleteItems(
                deviceIdentifier: asset.deviceIdentifier,
                sourceIdentifiers: requestedIdentifiers
            )
        } catch {
            let message = String(describing: error)
            try await journal.completeDeletionAttempt(
                id: entry.id,
                attemptID: attemptID,
                report: DeletionExecutionReport(
                    unresolved: Set(requestedIdentifiers),
                    error: message
                )
            )
            return ConnectedDeviceTransferResult(
                deviceIdentifier: asset.deviceIdentifier,
                sourceIdentifier: asset.sourceIdentifier,
                journalEntryID: entry.id,
                disposition: .transferred,
                resourceOutcomes: outcomes,
                verifiedDestinations: verifiedDestinations,
                deletion: .failed(message)
            )
        }

        let requested = Set(requestedIdentifiers)
        let unresolved = requested
            .subtracting(platformReport.deletedItemIDs)
            .subtracting(platformReport.failedItemIDs)
        let message = platformReport.failedItemIDs.isEmpty && unresolved.isEmpty
            ? nil
            : "ImageCaptureCore reported a partial or ambiguous deletion"
        try await journal.completeDeletionAttempt(
            id: entry.id,
            attemptID: attemptID,
            report: DeletionExecutionReport(
                deleted: platformReport.deletedItemIDs,
                failed: platformReport.failedItemIDs,
                unresolved: unresolved,
                error: message
            )
        )
        if let message {
            return ConnectedDeviceTransferResult(
                deviceIdentifier: asset.deviceIdentifier,
                sourceIdentifier: asset.sourceIdentifier,
                journalEntryID: entry.id,
                disposition: .transferred,
                resourceOutcomes: outcomes,
                verifiedDestinations: verifiedDestinations,
                deletion: .failed(message)
            )
        }

        // A failure to persist this state is not a device deletion failure: the
        // source may already be gone. Propagate it for reconciliation instead of
        // recording deleteFailed and inviting a blind destructive retry.
        return ConnectedDeviceTransferResult(
            deviceIdentifier: asset.deviceIdentifier,
            sourceIdentifier: asset.sourceIdentifier,
            journalEntryID: entry.id,
            disposition: .transferred,
            resourceOutcomes: outcomes,
            verifiedDestinations: verifiedDestinations,
            deletion: .deleted
        )
    }

    private func result(
        for asset: ConnectedDeviceTransferAsset,
        disposition: ConnectedDeviceTransferDisposition
    ) -> ConnectedDeviceTransferResult {
        ConnectedDeviceTransferResult(
            deviceIdentifier: asset.deviceIdentifier,
            sourceIdentifier: asset.sourceIdentifier,
            journalEntryID: nil,
            disposition: disposition,
            resourceOutcomes: [],
            deletion: .notRequested
        )
    }

    private func journalSourceIdentifier(for asset: ConnectedDeviceTransferAsset) -> String {
        "imagecapture:\(asset.deviceIdentifier):\(asset.sourceIdentifier)"
    }

    private func plannedDestinations(
        for resources: [ConnectedDeviceTransferResource],
        in directory: URL,
        renameStrategy: CollisionRenameStrategy?
    ) throws -> [URL] {
        var used: Set<String> = []
        return try resources.enumerated().map { index, resource in
            let original = safeFilename(resource.originalFilename, fallbackOrdinal: index + 1)
            var filename = original
            var key = collisionKey(original)
            var ordinal = 1
            while used.contains(key) {
                ordinal += 1
                filename = suffixedFilename(original, suffix: "-component-\(ordinal)")
                key = collisionKey(filename)
            }
            used.insert(key)
            if let renameStrategy {
                return try CollisionNameResolver().destination(
                    for: filename, in: directory, strategy: renameStrategy
                )
            }
            return directory.appendingPathComponent(filename, isDirectory: false)
        }
    }

    private func collisionKey(_ filename: String) -> String {
        filename.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private func safeFilename(_ original: String, fallbackOrdinal: Int) -> String {
        let component = URL(fileURLWithPath: original).lastPathComponent
        if component.isEmpty || component == "." || component == ".." {
            return "DeviceResource-\(fallbackOrdinal)"
        }
        return component
    }

    private func suffixedFilename(_ filename: String, suffix: String) -> String {
        let url = URL(fileURLWithPath: filename)
        let fileExtension = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return fileExtension.isEmpty
            ? stem + suffix
            : stem + suffix + "." + fileExtension
    }
}

private struct DeviceStagedResource: StagedResource {
    let resource: ConnectedDeviceTransferResource

    var expectedByteCount: UInt64? { resource.expectedByteCount }
    var expectedSHA256: String? { resource.expectedSHA256 }

    func write(to url: URL) async throws {
        try await resource.write(to: url)
    }
}
