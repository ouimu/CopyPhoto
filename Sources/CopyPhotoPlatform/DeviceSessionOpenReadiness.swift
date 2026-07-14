import Foundation

struct DeviceSessionOpenReadiness: Equatable {
    enum State: Equatable { case idle, waiting, opened, abandoned }
    enum OpenCallbackAction: Equatable { case accept, closeLateSession }

    // Physical-device evidence shows unlock/trust can complete more than 30s
    // after requestOpenSession. Keep it bounded while allowing user response.
    static let timeout: TimeInterval = 2 * 60
    private(set) var state: State = .idle
    private(set) var issuedRetry = false

    mutating func begin() -> Bool {
        guard state == .idle else { return false }
        state = .waiting
        issuedRetry = false
        return true
    }

    mutating func receiveOpenSuccess() -> OpenCallbackAction {
        guard state == .waiting else { return .closeLateSession }
        state = .opened
        return .accept
    }

    mutating func abandon() { state = .abandoned }
    mutating func didClose() { state = .idle }

    mutating func shouldRetryAfterTransientFailure(
        accessRestricted: Bool,
        hasOpenSession: Bool
    ) -> Bool {
        guard state == .waiting,
              !issuedRetry,
              !accessRestricted,
              !hasOpenSession else { return false }
        issuedRetry = true
        return true
    }
}
