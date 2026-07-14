import Foundation

/// Records ImageCapture catalog readiness without relying on callback timing.
/// The completion callback can arrive before, during, or after session-open.
struct DeviceCatalogReadiness: Equatable {
    /// Real iPhone catalogs near 70,000 items have taken over three minutes.
    /// Ten minutes bounds failure without rejecting healthy large libraries.
    static let largeCatalogTimeout: TimeInterval = 10 * 60
    static let incompleteStallTimeout: TimeInterval = 4 * 60
    static let stabilizationInterval: TimeInterval = 10
    private(set) var receivedCompleteCatalogCallback = false
    private var lastMediaFileCount: Int?
    private var unchangedSince: Date?
    private var lastObservedPercent: Int?
    private var lastObservedMediaFileCount: Int?
    private var lastObservedChangeAt: Date?

    mutating func receivedCompleteCatalog() {
        receivedCompleteCatalogCallback = true
    }

    func isReady(percentCompleted: Int) -> Bool {
        receivedCompleteCatalogCallback || percentCompleted >= 100
    }

    mutating func hasStalledBeforeReady(
        percentCompleted: Int,
        mediaFileCount: Int,
        now: Date
    ) -> Bool {
        guard !isReady(percentCompleted: percentCompleted) else {
            lastObservedPercent = percentCompleted
            lastObservedMediaFileCount = mediaFileCount
            lastObservedChangeAt = now
            return false
        }
        if lastObservedPercent != percentCompleted
            || lastObservedMediaFileCount != mediaFileCount
            || lastObservedChangeAt == nil {
            lastObservedPercent = percentCompleted
            lastObservedMediaFileCount = mediaFileCount
            lastObservedChangeAt = now
            return false
        }
        return now.timeIntervalSince(lastObservedChangeAt!) >= Self.incompleteStallTimeout
    }

    mutating func isStableComplete(
        percentCompleted: Int,
        mediaFileCount: Int,
        now: Date
    ) -> Bool {
        guard isReady(percentCompleted: percentCompleted) else {
            lastMediaFileCount = mediaFileCount
            unchangedSince = nil
            return false
        }
        if lastMediaFileCount != mediaFileCount || unchangedSince == nil {
            lastMediaFileCount = mediaFileCount
            unchangedSince = now
            return false
        }
        return now.timeIntervalSince(unchangedSince!) >= Self.stabilizationInterval
    }
}
