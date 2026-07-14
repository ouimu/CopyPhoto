import Foundation

/// The source is an explicit user choice. It must never be inferred from the
/// destination URL, volume type, bookmark state, or security-scope result.
public enum TransferSourceKind: String, Codable, Equatable, Sendable {
    case photosLibrary
    case connectedDevice
}

public enum DestinationAccessState: Equatable, Sendable {
    case ready(URL)
    case notSelected
    case savedBookmarkMissing
    case bookmarkCouldNotBeResolved
    case securityScopeDenied
    case notDirectory(URL)
}

public struct TransferStartRoute: Equatable, Sendable {
    public let source: TransferSourceKind
    public let destination: URL

    public init(source: TransferSourceKind, destination: URL) {
        self.source = source
        self.destination = destination
    }
}

public enum TransferStartError: Error, Equatable, Sendable {
    case destinationNotSelected
    case savedDestinationMissing
    case destinationBookmarkInvalid
    case destinationSecurityScopeDenied
    case destinationNotDirectory(URL)
}

extension TransferStartError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .destinationNotSelected:
            return "Choose a destination folder before starting."
        case .savedDestinationMissing:
            return "The saved destination is no longer available. Choose the destination folder again."
        case .destinationBookmarkInvalid:
            return "The saved destination permission is no longer valid. Choose the destination folder again to renew access."
        case .destinationSecurityScopeDenied:
            return "macOS denied access to the destination. Choose the folder again and allow access, then retry."
        case .destinationNotDirectory(let url):
            return "The destination is not a folder: \(url.path). Choose a writable folder."
        }
    }
}

public enum TransferStartRouter {
    /// Resolves destination preflight without changing or validating the source.
    /// Source capability errors belong to the selected source adapter and must
    /// be reported separately from destination permission failures.
    public static func route(
        source: TransferSourceKind,
        destination: DestinationAccessState
    ) throws -> TransferStartRoute {
        switch destination {
        case .ready(let url):
            return TransferStartRoute(source: source, destination: url)
        case .notSelected:
            throw TransferStartError.destinationNotSelected
        case .savedBookmarkMissing:
            throw TransferStartError.savedDestinationMissing
        case .bookmarkCouldNotBeResolved:
            throw TransferStartError.destinationBookmarkInvalid
        case .securityScopeDenied:
            throw TransferStartError.destinationSecurityScopeDenied
        case .notDirectory(let url):
            throw TransferStartError.destinationNotDirectory(url)
        }
    }
}
