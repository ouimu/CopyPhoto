import Foundation
import CryptoKit

public enum CollisionPolicy: String, Codable, Sendable { case skip, replace }

/// `move` means export, verify and publish first, then ask the source adapter
/// to delete the source. A failed or skipped export must never trigger deletion.
public enum TransferMode: String, Codable, Sendable { case copy, move }

public enum TransferOutcome: String, Codable, Equatable, Sendable {
    case copied, skipped, replaced
}

public struct VerifiedTransfer: Codable, Equatable, Sendable {
    public let outcome: TransferOutcome
    public let byteCount: UInt64
    public let sha256: String

    public init(outcome: TransferOutcome, byteCount: UInt64, sha256: String) {
        self.outcome = outcome
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public enum TransferEngineError: Error, Equatable, Sendable {
    case destinationIsNotARegularFile
    case stagedOutputIsNotARegularFile
    case stagedOutputIsEmpty
    case stagedOutputByteCountMismatch(expected: UInt64, actual: UInt64)
    case stagedOutputSHA256Mismatch(expected: String, actual: String)
    case publishedOutputMissing
    case publishedOutputIsNotARegularFile
    case publishedOutputByteCountMismatch(expected: UInt64, actual: UInt64)
    case publishedOutputSHA256Mismatch(expected: String, actual: String)
}

extension TransferEngineError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .destinationIsNotARegularFile:
            return "The destination name belongs to a folder or special file."
        case .stagedOutputIsNotARegularFile:
            return "The source did not produce a regular file."
        case .stagedOutputIsEmpty:
            return "The downloaded source file is empty."
        case .stagedOutputByteCountMismatch(let expected, let actual):
            return "Downloaded byte count did not match the source (expected \(expected), got \(actual))."
        case .stagedOutputSHA256Mismatch:
            return "Downloaded content did not match the source checksum."
        case .publishedOutputMissing:
            return "The destination file was missing immediately after publication."
        case .publishedOutputIsNotARegularFile:
            return "The published destination is not a regular file."
        case .publishedOutputByteCountMismatch(let expected, let actual):
            return "Published byte count failed verification (expected \(expected), got \(actual))."
        case .publishedOutputSHA256Mismatch:
            return "Published destination content failed checksum verification."
        }
    }
}

public protocol StagedResource: Sendable {
    /// Authoritative source metadata, when the source API exposes it. The
    /// engine validates both values against staging before publishing.
    var expectedByteCount: UInt64? { get }
    var expectedSHA256: String? { get }

    /// Writes the complete source resource to `url`. The URL is always a unique
    /// staging URL in the destination directory, never the final destination.
    func write(to url: URL) async throws
}

public extension StagedResource {
    var expectedByteCount: UInt64? { nil }
    var expectedSHA256: String? { nil }
}

public struct TransferEngine {
    private let files: FileManager

    public init(files: FileManager = .default) { self.files = files }

    public func transfer(
        _ resource: any StagedResource,
        to destination: URL,
        policy: CollisionPolicy
    ) async throws -> TransferOutcome {
        try await transferVerified(resource, to: destination, policy: policy).outcome
    }

    /// Returns the digest of the exact staged bytes that were published. This
    /// lets the durable journal reconcile every resource after a crash without
    /// trusting only a filename or a destination directory.
    public func transferVerified(
        _ resource: any StagedResource,
        to destination: URL,
        policy: CollisionPolicy
    ) async throws -> VerifiedTransfer {
        let existed = files.fileExists(atPath: destination.path)
        if existed {
            let destinationAttributes = try files.attributesOfItem(atPath: destination.path)
            guard destinationAttributes[.type] as? FileAttributeType == .typeRegular else {
                // Never let Replace remove a directory, symlink, or special file.
                throw TransferEngineError.destinationIsNotARegularFile
            }
            if policy == .skip {
                let attributes = try files.attributesOfItem(atPath: destination.path)
                let byteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                return VerifiedTransfer(
                    outcome: .skipped,
                    byteCount: byteCount,
                    sha256: try Self.sha256(of: destination)
                )
            }
        }

        let directory = destination.deletingLastPathComponent()
        let staging = directory.appendingPathComponent(".copyphoto-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: staging) }

        try await resource.write(to: staging)
        // Some platform writers (notably PhotoKit/ImageCaptureCore callbacks)
        // cannot be interrupted immediately. If cancellation arrived while the
        // source API was writing, never publish the completed staging file.
        try Task.checkCancellation()
        let attributes = try files.attributesOfItem(atPath: staging.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw TransferEngineError.stagedOutputIsNotARegularFile
        }
        let actualByteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard actualByteCount > 0 else {
            throw TransferEngineError.stagedOutputIsEmpty
        }
        if let expectedByteCount = resource.expectedByteCount,
           expectedByteCount != actualByteCount {
            throw TransferEngineError.stagedOutputByteCountMismatch(
                expected: expectedByteCount,
                actual: actualByteCount
            )
        }
        let actualSHA256 = try Self.sha256(of: staging)
        if let expectedSHA256 = resource.expectedSHA256 {
            let normalizedExpected = expectedSHA256.lowercased()
            guard normalizedExpected == actualSHA256 else {
                throw TransferEngineError.stagedOutputSHA256Mismatch(
                    expected: normalizedExpected,
                    actual: actualSHA256
                )
            }
        }
        try Task.checkCancellation()

        let outcome: TransferOutcome
        if existed {
            _ = try files.replaceItemAt(destination, withItemAt: staging)
            outcome = .replaced
        } else {
            try files.moveItem(at: staging, to: destination)
            outcome = .copied
        }

        // A successful filesystem call is not sufficient evidence for Move.
        // Re-open the published destination and verify the exact bytes before
        // reporting success or allowing a coordinator to delete the source.
        guard files.fileExists(atPath: destination.path) else {
            throw TransferEngineError.publishedOutputMissing
        }
        let publishedAttributes = try files.attributesOfItem(atPath: destination.path)
        guard publishedAttributes[.type] as? FileAttributeType == .typeRegular else {
            throw TransferEngineError.publishedOutputIsNotARegularFile
        }
        let publishedByteCount = (publishedAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard publishedByteCount == actualByteCount else {
            throw TransferEngineError.publishedOutputByteCountMismatch(
                expected: actualByteCount,
                actual: publishedByteCount
            )
        }
        let publishedSHA256 = try Self.sha256(of: destination)
        guard publishedSHA256 == actualSHA256 else {
            throw TransferEngineError.publishedOutputSHA256Mismatch(
                expected: actualSHA256,
                actual: publishedSHA256
            )
        }
        return VerifiedTransfer(outcome: outcome, byteCount: publishedByteCount, sha256: publishedSHA256)
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
