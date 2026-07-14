import CopyPhotoCore
import Foundation

public enum PhotoAssetDeletionResult: Sendable, Equatable {
    case notRequested
    case deleted
    case failed(String)
}

public enum PhotoAssetTransferDisposition: Sendable, Equatable {
    case transferred
    case skipped
}

/// Asset-level result. `resourceOutcomes` contains one entry for every
/// underlying PhotoKit resource only when the asset was fully transferred.
public struct PhotoAssetTransferResult: Sendable, Equatable {
    public let assetIdentifier: String
    public let journalEntryID: UUID?
    public let disposition: PhotoAssetTransferDisposition
    public let resourceOutcomes: [TransferOutcome]
    /// Exact destination URLs whose bytes were published and verified.
    public let verifiedDestinations: [URL]
    public let deletion: PhotoAssetDeletionResult

    public init(
        assetIdentifier: String,
        journalEntryID: UUID?,
        disposition: PhotoAssetTransferDisposition,
        resourceOutcomes: [TransferOutcome],
        verifiedDestinations: [URL] = [],
        deletion: PhotoAssetDeletionResult
    ) {
        self.assetIdentifier = assetIdentifier
        self.journalEntryID = journalEntryID
        self.disposition = disposition
        self.resourceOutcomes = resourceOutcomes
        self.verifiedDestinations = verifiedDestinations
        self.deletion = deletion
    }
}

public enum PhotoTransferCoordinatorError: Error, Sendable, Equatable {
    case assetHasNoResources(String)
    case destinationIsNotDirectory(URL)
}

/// Coordinates a complete Photos asset as one logical transfer unit.
///
/// Every resource is published and verified by `TransferEngine` before an
/// asset-level delete is requested. This is important for compound assets such
/// as Live Photos and RAW+JPEG pairs: PhotoKit deletes the whole PHAsset rather
/// than one resource at a time.
public struct PhotoTransferCoordinator {
    private let source: PhotoLibrarySource
    private let engine: TransferEngine
    private let journal: TransferJournal

    public init(
        source: PhotoLibrarySource = PhotoLibrarySource(),
        engine: TransferEngine = TransferEngine(),
        journal: TransferJournal
    ) {
        self.source = source
        self.engine = engine
        self.journal = journal
    }

    /// Transfers assets serially. Serial operation avoids multiple large iCloud
    /// downloads competing for memory, bandwidth, and destination I/O.
    public func transfer(
        assets: [PhotoLibraryAsset],
        to destinationDirectory: URL,
        policy: CollisionPolicy,
        mode: TransferMode,
        renameStrategy: CollisionRenameStrategy? = nil
    ) async throws -> [PhotoAssetTransferResult] {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: destinationDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw PhotoTransferCoordinatorError.destinationIsNotDirectory(destinationDirectory)
        }

        var results: [PhotoAssetTransferResult] = []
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
        asset: PhotoLibraryAsset,
        to destinationDirectory: URL,
        policy: CollisionPolicy,
        mode: TransferMode,
        renameStrategy: CollisionRenameStrategy? = nil
    ) async throws -> PhotoAssetTransferResult {
        let files = FileManager.default
        guard !asset.resources.isEmpty else {
            throw PhotoTransferCoordinatorError.assetHasNoResources(asset.id)
        }

        let destinations = try plannedDestinations(
            for: asset.resources,
            in: destinationDirectory,
            renameStrategy: renameStrategy
        )

        // Skip is asset-level. If any component collides, write none of them and
        // never delete the source asset. This prevents a partial Live Photo move.
        if policy == .skip,
           destinations.contains(where: { files.fileExists(atPath: $0.path) }) {
            return PhotoAssetTransferResult(
                assetIdentifier: asset.id,
                journalEntryID: nil,
                disposition: .skipped,
                resourceOutcomes: [],
                deletion: .notRequested
            )
        }


        let manifestIdentifiers = asset.resources.enumerated().map { index, resource in
            "\(resource.id)|resource:\(index)"
        }

        let entry = TransferJournalEntry(
            sourceIdentifier: asset.id,
            destination: destinationDirectory,
            mode: mode,
            resources: zip(zip(asset.resources, destinations), manifestIdentifiers).map { pair, identifier in
                let (resource, destination) = pair
                return TransferJournalResource(
                    sourceIdentifier: identifier,
                    originalFilename: resource.originalFilename,
                    plannedDestination: destination
                )
            },
            deletionIdentifiers: [asset.id]
        )
        try await journal.add(entry)

        var outcomes: [TransferOutcome] = []
        var verifiedDestinations: [URL] = []
        outcomes.reserveCapacity(asset.resources.count)
        for ((resource, destination), manifestIdentifier) in zip(
            zip(asset.resources, destinations), manifestIdentifiers
        ) {
            try Task.checkCancellation()
            let verified = try await engine.transferVerified(resource, to: destination, policy: policy)
            // A source callback may complete after cancellation. The engine
            // prevents publication in that case; this second checkpoint also
            // prevents an already-published last resource from reaching delete.
            try Task.checkCancellation()
            // A collision can still race the preflight check. Treat the asset as
            // incomplete and retain its source rather than risking data loss.
            guard verified.outcome != .skipped else {
                return PhotoAssetTransferResult(
                    assetIdentifier: asset.id,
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

        // TransferEngine returns only after each staged nonempty file has been
        // published. Persist the required state sequence before any deletion.
        try await journal.transition(id: entry.id, to: .staged)
        try await journal.transition(id: entry.id, to: .finalized)

        guard mode == .move else {
            return PhotoAssetTransferResult(
                assetIdentifier: asset.id,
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
        do {
            try await source.deleteAssets(localIdentifiers: [asset.id])
        } catch {
            let message = String(describing: error)
            try await journal.completeDeletionAttempt(
                id: entry.id,
                attemptID: attemptID,
                report: DeletionExecutionReport(unresolved: [asset.id], error: message)
            )
            return PhotoAssetTransferResult(
                assetIdentifier: asset.id,
                journalEntryID: entry.id,
                disposition: .transferred,
                resourceOutcomes: outcomes,
                verifiedDestinations: verifiedDestinations,
                deletion: .failed(message)
            )
        }

        // Keep journal persistence failures distinct from source deletion
        // failures. At this point the source may already be in Recently Deleted,
        // so incorrectly recording deleteFailed would invite a misleading retry.
        try await journal.completeDeletionAttempt(
            id: entry.id,
            attemptID: attemptID,
            report: DeletionExecutionReport(deleted: [asset.id])
        )
        return PhotoAssetTransferResult(
            assetIdentifier: asset.id,
            journalEntryID: entry.id,
            disposition: .transferred,
            resourceOutcomes: outcomes,
            verifiedDestinations: verifiedDestinations,
            deletion: .deleted
        )
    }

    /// Produces unique names for multiple resources belonging to one asset while
    /// preserving the original filename whenever it is unambiguous.
    private func plannedDestinations(
        for resources: [PhotoLibraryResource],
        in directory: URL,
        renameStrategy: CollisionRenameStrategy?
    ) throws -> [URL] {
        var used: Set<String> = []
        return try resources.enumerated().map { index, resource in
            let original = safeFilename(resource.originalFilename, fallbackOrdinal: index + 1)
            let originalKey = original.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            var filename = original
            var key = originalKey
            var ordinal = 1
            while used.contains(key) {
                ordinal += 1
                filename = suffixedFilename(
                    original,
                    suffix: "-r\(resource.resourceType.rawValue)-\(ordinal)"
                )
                key = filename.folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: Locale(identifier: "en_US_POSIX")
                )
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

    private func safeFilename(_ original: String, fallbackOrdinal: Int) -> String {
        let component = URL(fileURLWithPath: original).lastPathComponent
        if component.isEmpty || component == "." || component == ".." {
            return "PhotoResource-\(fallbackOrdinal)"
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
