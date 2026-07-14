import Foundation

/// Persists access to the user-selected destination without retaining an
/// always-active security scope. The UI is responsible for obtaining the URL
/// from `NSOpenPanel`; this type owns only validation and bookmark lifecycle.
@MainActor
public final class DestinationBookmarkStore {
    public enum StoreError: Error, Equatable, Sendable {
        case destinationIsNotDirectory
        case noSavedDestination
        case bookmarkCouldNotBeResolved
        case securityScopeDenied
    }

    private let defaults: UserDefaults
    private let key: String

    public init(
        defaults: UserDefaults = .standard,
        key: String = "CopyPhoto.destination.securityScopedBookmark"
    ) {
        self.defaults = defaults
        self.key = key
    }

    /// Validates and saves a bookmark for a directory selected by the user.
    /// Call this while the app still has access granted by the open panel.
    public func save(_ destination: URL) throws {
        let values = try destination.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else {
            throw StoreError.destinationIsNotDirectory
        }

        let bookmark = try destination.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(bookmark, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }

    public var hasSavedDestination: Bool {
        defaults.data(forKey: key) != nil
    }

    /// Resolves the bookmark and brackets one operation with balanced
    /// `startAccessingSecurityScopedResource` / `stopAccessing...` calls.
    ///
    /// Move callers should perform the final destination existence and content
    /// verification inside this closure immediately before asking a source
    /// adapter to delete anything. Merely resolving a bookmark is not evidence
    /// that the destination is still mounted or contains verified output.
    public func withResolvedDestination<T: Sendable>(
        _ operation: @MainActor (URL) async throws -> T
    ) async throws -> T {
        guard let bookmark = defaults.data(forKey: key) else {
            throw StoreError.noSavedDestination
        }

        var isStale = false
        let destination: URL
        do {
            destination = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw StoreError.bookmarkCouldNotBeResolved
        }

        guard destination.startAccessingSecurityScopedResource() else {
            throw StoreError.securityScopeDenied
        }
        defer { destination.stopAccessingSecurityScopedResource() }

        if isStale {
            // Refresh only after access succeeds. If refreshing fails, the
            // current operation can still use the resolved scope; preserving
            // the previous bookmark lets the caller retry or choose a folder.
            if let refreshed = try? destination.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                defaults.set(refreshed, forKey: key)
            }
        }

        return try await operation(destination)
    }
}
