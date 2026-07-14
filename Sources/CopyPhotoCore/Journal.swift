import CryptoKit
import Foundation

public enum TransferJournalState: String, Codable, Sendable, CaseIterable {
    case planned
    case staged
    case finalized
    case deleteRequested
    case deleted
    case deleteFailed
}

public enum TransferJournalResourceState: String, Codable, Sendable {
    case planned
    case published
}

public struct TransferJournalResource: Codable, Equatable, Sendable, Identifiable {
    public let sourceIdentifier: String
    public let originalFilename: String
    public let plannedDestination: URL
    public private(set) var finalDestination: URL?
    public let expectedByteCount: UInt64?
    public let expectedSHA256: String?
    public private(set) var verifiedByteCount: UInt64?
    public private(set) var verifiedSHA256: String?
    public private(set) var outcome: TransferOutcome?
    public private(set) var state: TransferJournalResourceState

    public var id: String { sourceIdentifier }

    public init(
        sourceIdentifier: String,
        originalFilename: String,
        plannedDestination: URL,
        expectedByteCount: UInt64? = nil,
        expectedSHA256: String? = nil
    ) {
        self.sourceIdentifier = sourceIdentifier
        self.originalFilename = originalFilename
        self.plannedDestination = plannedDestination
        self.expectedByteCount = expectedByteCount
        self.expectedSHA256 = expectedSHA256?.lowercased()
        finalDestination = nil
        verifiedByteCount = nil
        verifiedSHA256 = nil
        outcome = nil
        state = .planned
    }

    fileprivate mutating func recordPublished(
        finalDestination: URL,
        verification: VerifiedTransfer
    ) {
        self.finalDestination = finalDestination
        verifiedByteCount = verification.byteCount
        verifiedSHA256 = verification.sha256.lowercased()
        outcome = verification.outcome
        state = .published
    }

    fileprivate func validate() throws {
        guard !sourceIdentifier.isEmpty else { throw TransferJournalError.emptyResourceIdentifier }
        switch state {
        case .planned:
            guard finalDestination == nil,
                  verifiedByteCount == nil,
                  verifiedSHA256 == nil,
                  outcome == nil else {
                throw TransferJournalError.invalidResourceManifest(sourceIdentifier)
            }
        case .published:
            guard finalDestination != nil,
                  verifiedByteCount != nil,
                  verifiedSHA256?.isEmpty == false,
                  outcome != nil else {
                throw TransferJournalError.invalidResourceManifest(sourceIdentifier)
            }
        }
    }
}

public enum TransferJournalDeletionOutcome: String, Codable, Sendable {
    case notRequested
    case requested
    case deleted
    case failed
    case unknown
}

public struct TransferJournalDeletionItem: Codable, Equatable, Sendable, Identifiable {
    public let sourceIdentifier: String
    public private(set) var outcome: TransferJournalDeletionOutcome
    public private(set) var error: String?

    public var id: String { sourceIdentifier }

    public init(
        sourceIdentifier: String,
        outcome: TransferJournalDeletionOutcome = .notRequested,
        error: String? = nil
    ) {
        self.sourceIdentifier = sourceIdentifier
        self.outcome = outcome
        self.error = error
    }

    fileprivate mutating func markRequested() {
        guard outcome != .deleted else { return }
        outcome = .requested
        error = nil
    }

    fileprivate mutating func update(outcome: TransferJournalDeletionOutcome, error: String?) {
        self.outcome = outcome
        self.error = error
    }

    fileprivate func validate() throws {
        guard !sourceIdentifier.isEmpty else { throw TransferJournalError.emptyDeletionIdentifier }
        if outcome == .failed || outcome == .unknown {
            guard error?.isEmpty == false else { throw TransferJournalError.missingDeletionItemError(sourceIdentifier) }
        } else if error != nil {
            throw TransferJournalError.unexpectedDeletionItemError(sourceIdentifier)
        }
    }
}

public enum TransferJournalDeletionAttemptKind: String, Codable, Sendable {
    case initial
    case recovery
}

/// One durable source-deletion request. Attempts are appended and retained so
/// a later recovery can never erase evidence of an earlier ambiguous request.
public struct TransferJournalDeletionAttempt: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let kind: TransferJournalDeletionAttemptKind
    public let sourceReconciliationID: UUID?
    public let userConfirmationID: UUID?
    public let requestedIdentifiers: [String]
    public let requestedAt: Date
    public private(set) var outcomes: [TransferJournalDeletionItem]
    public private(set) var completedAt: Date?

    fileprivate init(
        id: UUID = UUID(),
        kind: TransferJournalDeletionAttemptKind,
        sourceReconciliationID: UUID? = nil,
        userConfirmationID: UUID? = nil,
        requestedIdentifiers: [String],
        requestedAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.sourceReconciliationID = sourceReconciliationID
        self.userConfirmationID = userConfirmationID
        self.requestedIdentifiers = requestedIdentifiers
        self.requestedAt = requestedAt
        outcomes = requestedIdentifiers.map {
            TransferJournalDeletionItem(sourceIdentifier: $0, outcome: .requested)
        }
        completedAt = nil
    }

    fileprivate mutating func recordOutcomes(
        deleted: Set<String>,
        failed: Set<String>,
        unresolved: Set<String>,
        error: String?
    ) {
        for index in outcomes.indices {
            let identifier = outcomes[index].sourceIdentifier
            if deleted.contains(identifier) {
                outcomes[index].update(outcome: .deleted, error: nil)
            } else if failed.contains(identifier) {
                outcomes[index].update(outcome: .failed, error: error ?? "Deletion failed")
            } else if unresolved.contains(identifier) {
                outcomes[index].update(outcome: .unknown, error: error ?? "Deletion result is ambiguous")
            }
        }
    }

    fileprivate mutating func finishAsFailed(error: String, at date: Date) {
        for index in outcomes.indices where outcomes[index].outcome == .requested {
            outcomes[index].update(outcome: .unknown, error: error)
        }
        completedAt = date
    }

    fileprivate mutating func finishAsDeleted(at date: Date) throws {
        guard outcomes.allSatisfy({ $0.outcome == .deleted }) else {
            throw TransferJournalError.incompleteDeletionOutcomes
        }
        completedAt = date
    }

    fileprivate func validate(knownDeletionIdentifiers: Set<String>) throws {
        guard !requestedIdentifiers.isEmpty else { throw TransferJournalError.emptyDeletionAttempt }
        guard Set(requestedIdentifiers).count == requestedIdentifiers.count else {
            throw TransferJournalError.duplicateDeletionAttemptIdentifier
        }
        guard Set(requestedIdentifiers).isSubset(of: knownDeletionIdentifiers) else {
            throw TransferJournalError.unknownDeletionIdentifiers(
                Array(Set(requestedIdentifiers).subtracting(knownDeletionIdentifiers)).sorted()
            )
        }
        guard outcomes.map(\.sourceIdentifier) == requestedIdentifiers else {
            throw TransferJournalError.invalidDeletionAttempt(id)
        }
        try outcomes.forEach { try $0.validate() }
        if let completedAt, completedAt < requestedAt {
            throw TransferJournalError.invalidDeletionAttempt(id)
        }
        if kind == .initial {
            guard sourceReconciliationID == nil, userConfirmationID == nil else {
                throw TransferJournalError.invalidDeletionAttempt(id)
            }
        } else {
            guard sourceReconciliationID != nil, userConfirmationID != nil else {
                throw TransferJournalError.invalidDeletionAttempt(id)
            }
        }
    }
}

public enum TransferJournalSourcePresence: String, Codable, Sendable {
    case present
    case absent
    case unavailable
}

public struct TransferJournalSourcePresenceItem: Codable, Equatable, Sendable, Identifiable {
    public let sourceIdentifier: String
    public let presence: TransferJournalSourcePresence
    public let detail: String?

    public var id: String { sourceIdentifier }

    public init(
        sourceIdentifier: String,
        presence: TransferJournalSourcePresence,
        detail: String? = nil
    ) {
        self.sourceIdentifier = sourceIdentifier
        self.presence = presence
        self.detail = detail
    }
}

/// A point-in-time, source-adapter observation. Each observation is retained;
/// retry authorization accepts only the latest complete observation.
public struct TransferJournalSourceReconciliation: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let sourceIdentity: String
    public let observedAt: Date
    public let items: [TransferJournalSourcePresenceItem]

    public init(
        id: UUID = UUID(),
        sourceIdentity: String,
        observedAt: Date = Date(),
        items: [TransferJournalSourcePresenceItem]
    ) {
        self.id = id
        self.sourceIdentity = sourceIdentity
        self.observedAt = observedAt
        self.items = items
    }
}

public struct DeletionRetryConfirmation: Equatable, Sendable {
    public let id: UUID
    public let confirmedAt: Date

    public init(id: UUID = UUID(), confirmedAt: Date = Date()) {
        self.id = id
        self.confirmedAt = confirmedAt
    }
}

public struct DeletionRetryAuthorization: Equatable, Sendable {
    public let attemptID: UUID?
    public let sourceIdentity: String
    public let sourceIdentifiers: [String]
}

public struct DeletionExecutionReport: Equatable, Sendable {
    public let deleted: Set<String>
    public let failed: Set<String>
    public let unresolved: Set<String>
    public let error: String?

    public init(
        deleted: Set<String> = [],
        failed: Set<String> = [],
        unresolved: Set<String> = [],
        error: String? = nil
    ) {
        self.deleted = deleted
        self.failed = failed
        self.unresolved = unresolved
        self.error = error
    }
}

public struct TransferJournalEntry: Codable, Equatable, Sendable, Identifiable {
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    public let id: UUID
    public let operationKey: String
    public let sourceIdentifier: String
    public let destination: URL
    public let mode: TransferMode
    public private(set) var resources: [TransferJournalResource]
    public private(set) var deletionItems: [TransferJournalDeletionItem]
    public private(set) var deletionAttempts: [TransferJournalDeletionAttempt]
    public private(set) var sourceReconciliations: [TransferJournalSourceReconciliation]
    public private(set) var state: TransferJournalState
    public private(set) var lastError: String?
    public private(set) var updatedAt: Date

    public init(
        id: UUID = UUID(),
        operationKey: String? = nil,
        sourceIdentifier: String,
        destination: URL,
        mode: TransferMode,
        resources: [TransferJournalResource] = [],
        deletionIdentifiers: [String] = [],
        deletionAttempts: [TransferJournalDeletionAttempt] = [],
        sourceReconciliations: [TransferJournalSourceReconciliation] = [],
        state: TransferJournalState = .planned,
        lastError: String? = nil,
        updatedAt: Date = Date()
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.sourceIdentifier = sourceIdentifier
        self.destination = destination
        self.mode = mode
        self.resources = resources
        deletionItems = deletionIdentifiers.map { TransferJournalDeletionItem(sourceIdentifier: $0) }
        self.deletionAttempts = deletionAttempts
        self.sourceReconciliations = sourceReconciliations
        self.state = state
        self.lastError = lastError
        self.updatedAt = updatedAt
        self.operationKey = operationKey ?? Self.makeOperationKey(
            sourceIdentifier: sourceIdentifier,
            destination: destination,
            mode: mode
        )
    }

    public static func makeOperationKey(
        sourceIdentifier: String,
        destination: URL,
        mode: TransferMode
    ) -> String {
        let path = destination.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let material = "copyphoto-operation-v1\u{0}\(mode.rawValue)\u{0}\(sourceIdentifier)\u{0}\(path)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return "v1:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    public mutating func transition(
        to newState: TransferJournalState,
        error: String? = nil,
        at date: Date = Date()
    ) throws {
        if newState == state {
            if newState == .deleteFailed, let error { lastError = error }
            updatedAt = date
            return
        }

        let allowed: Bool
        switch (state, newState) {
        case (.planned, .staged),
             (.staged, .finalized),
             (.deleteRequested, .deleted),
             (.deleteRequested, .deleteFailed):
            allowed = true
        case (.finalized, .deleteRequested):
            allowed = mode == .move
        default:
            allowed = false
        }
        guard allowed else {
            throw TransferJournalError.invalidTransition(from: state, to: newState, mode: mode)
        }
        if newState == .finalized,
           !resources.isEmpty,
           resources.contains(where: { $0.state != .published }) {
            throw TransferJournalError.incompleteResourceManifest
        }
        if newState == .deleteFailed {
            guard let error, !error.isEmpty else { throw TransferJournalError.missingDeleteError }
            lastError = error
            for index in deletionItems.indices where deletionItems[index].outcome == .requested {
                deletionItems[index].update(outcome: .unknown, error: error)
            }
            if let index = activeDeletionAttemptIndex {
                deletionAttempts[index].finishAsFailed(error: error, at: date)
            }
        } else {
            lastError = nil
        }
        if newState == .deleteRequested {
            let requested = deletionItems
                .filter { $0.outcome != .deleted }
                .map(\.sourceIdentifier)
            for index in deletionItems.indices { deletionItems[index].markRequested() }
            if !requested.isEmpty {
                deletionAttempts.append(TransferJournalDeletionAttempt(
                    kind: .initial,
                    requestedIdentifiers: requested,
                    requestedAt: date
                ))
            }
        } else if newState == .deleted {
            guard deletionItems.allSatisfy({ $0.outcome == .deleted }) else {
                throw TransferJournalError.incompleteDeletionOutcomes
            }
            if let index = activeDeletionAttemptIndex {
                try deletionAttempts[index].finishAsDeleted(at: date)
            }
        }
        state = newState
        updatedAt = date
    }

    fileprivate mutating func recordPublishedResource(
        sourceIdentifier: String,
        finalDestination: URL,
        verification: VerifiedTransfer,
        at date: Date
    ) throws {
        guard let index = resources.firstIndex(where: { $0.sourceIdentifier == sourceIdentifier }) else {
            throw TransferJournalError.resourceNotFound(sourceIdentifier)
        }
        resources[index].recordPublished(finalDestination: finalDestination, verification: verification)
        updatedAt = date
    }

    fileprivate mutating func recordDeletionOutcomes(
        attemptID: UUID?,
        deleted: Set<String>,
        failed: Set<String>,
        unresolved: Set<String>,
        error: String?,
        at date: Date
    ) throws {
        guard deleted.isDisjoint(with: failed),
              deleted.isDisjoint(with: unresolved),
              failed.isDisjoint(with: unresolved) else {
            throw TransferJournalError.overlappingDeletionOutcomes
        }
        let known = Set(deletionItems.map(\.sourceIdentifier))
        let reported = deleted.union(failed).union(unresolved)
        guard reported.isSubset(of: known) else {
            throw TransferJournalError.unknownDeletionIdentifiers(Array(reported.subtracting(known)).sorted())
        }
        for index in deletionItems.indices {
            let identifier = deletionItems[index].sourceIdentifier
            if deleted.contains(identifier) {
                deletionItems[index].update(outcome: .deleted, error: nil)
            } else if failed.contains(identifier) {
                deletionItems[index].update(outcome: .failed, error: error ?? "Deletion failed")
            } else if unresolved.contains(identifier) {
                deletionItems[index].update(outcome: .unknown, error: error ?? "Deletion result is ambiguous")
            }
        }
        if let attemptID {
            guard let index = deletionAttempts.firstIndex(where: { $0.id == attemptID }),
                  deletionAttempts[index].completedAt == nil else {
                throw TransferJournalError.deletionAttemptNotActive(attemptID)
            }
            deletionAttempts[index].recordOutcomes(
                deleted: deleted,
                failed: failed,
                unresolved: unresolved,
                error: error
            )
        } else if let index = activeDeletionAttemptIndex {
            deletionAttempts[index].recordOutcomes(
                deleted: deleted,
                failed: failed,
                unresolved: unresolved,
                error: error
            )
        }
        updatedAt = date
    }

    fileprivate mutating func appendSourceReconciliation(
        _ reconciliation: TransferJournalSourceReconciliation
    ) throws {
        guard mode == .move else {
            throw TransferJournalError.invalidState(state: state, mode: mode)
        }
        guard [.finalized, .deleteRequested, .deleteFailed].contains(state) else {
            throw TransferJournalError.reconciliationNotAllowed(state)
        }
        // A prepared request without a durable terminal result is ambiguous
        // after recovery. Close only its journal record; do not infer whether
        // the source was deleted. The fresh observation below decides that.
        if let index = activeDeletionAttemptIndex {
            let message = "A previous deletion request ended without a durable result"
            deletionAttempts[index].finishAsFailed(error: message, at: reconciliation.observedAt)
            for itemIndex in deletionItems.indices
            where deletionItems[itemIndex].outcome == .requested {
                deletionItems[itemIndex].update(outcome: .unknown, error: message)
            }
            state = .deleteFailed
            lastError = message
        }
        try validate(reconciliation: reconciliation)
        guard !sourceReconciliations.contains(where: { $0.id == reconciliation.id }) else {
            throw TransferJournalError.duplicateSourceReconciliation(reconciliation.id)
        }
        sourceReconciliations.append(reconciliation)
        updatedAt = reconciliation.observedAt
    }

    fileprivate mutating func completeDeletionAttempt(
        attemptID: UUID,
        report: DeletionExecutionReport,
        at date: Date
    ) throws {
        guard let index = activeDeletionAttemptIndex,
              deletionAttempts[index].id == attemptID else {
            throw TransferJournalError.deletionAttemptNotActive(attemptID)
        }
        let requested = Set(deletionAttempts[index].requestedIdentifiers)
        let reported = report.deleted.union(report.failed).union(report.unresolved)
        guard reported.isSubset(of: requested) else {
            throw TransferJournalError.unknownDeletionIdentifiers(
                Array(reported.subtracting(requested)).sorted()
            )
        }
        let unresolved = report.unresolved.union(requested.subtracting(reported))
        let hasFailure = !report.failed.isEmpty || !unresolved.isEmpty
        let message = report.error
            ?? (hasFailure ? "Deletion was not confirmed for every requested source item" : nil)
        try recordDeletionOutcomes(
            attemptID: attemptID,
            deleted: report.deleted,
            failed: report.failed,
            unresolved: unresolved,
            error: message,
            at: date
        )
        if hasFailure {
            try transition(to: .deleteFailed, error: message, at: date)
        } else {
            try transition(to: .deleted, at: date)
        }
    }

    fileprivate mutating func beginConfirmedDeletionRetry(
        reconciliationID: UUID,
        confirmation: DeletionRetryConfirmation,
        at date: Date
    ) throws -> DeletionRetryAuthorization {
        guard mode == .move,
              [.finalized, .deleteRequested, .deleteFailed].contains(state) else {
            throw TransferJournalError.reconciliationNotAllowed(state)
        }
        guard activeDeletionAttemptIndex == nil else {
            throw TransferJournalError.deletionAttemptAlreadyActive
        }
        guard let reconciliation = sourceReconciliations.last,
              reconciliation.id == reconciliationID else {
            throw TransferJournalError.staleSourceReconciliation(reconciliationID)
        }
        guard confirmation.confirmedAt >= reconciliation.observedAt else {
            throw TransferJournalError.confirmationPredatesReconciliation
        }
        guard reconciliation.items.allSatisfy({ $0.presence != .unavailable }) else {
            throw TransferJournalError.sourcePresenceUnavailable
        }

        let present = Set(reconciliation.items.compactMap {
            $0.presence == .present ? $0.sourceIdentifier : nil
        })
        let absent = Set(reconciliation.items.compactMap {
            $0.presence == .absent ? $0.sourceIdentifier : nil
        })
        for index in deletionItems.indices where absent.contains(deletionItems[index].sourceIdentifier) {
            deletionItems[index].update(outcome: .deleted, error: nil)
        }
        let retryIdentifiers = deletionItems.compactMap { item in
            present.contains(item.sourceIdentifier) && item.outcome != .deleted
                ? item.sourceIdentifier
                : nil
        }

        lastError = nil
        if retryIdentifiers.isEmpty {
            guard deletionItems.allSatisfy({ $0.outcome == .deleted }) else {
                throw TransferJournalError.incompleteDeletionOutcomes
            }
            state = .deleted
            updatedAt = date
            return DeletionRetryAuthorization(
                attemptID: nil,
                sourceIdentity: reconciliation.sourceIdentity,
                sourceIdentifiers: []
            )
        }

        let attempt = TransferJournalDeletionAttempt(
            kind: .recovery,
            sourceReconciliationID: reconciliation.id,
            userConfirmationID: confirmation.id,
            requestedIdentifiers: retryIdentifiers,
            requestedAt: date
        )
        deletionAttempts.append(attempt)
        for index in deletionItems.indices where retryIdentifiers.contains(deletionItems[index].sourceIdentifier) {
            deletionItems[index].markRequested()
        }
        state = .deleteRequested
        updatedAt = date
        return DeletionRetryAuthorization(
            attemptID: attempt.id,
            sourceIdentity: reconciliation.sourceIdentity,
            sourceIdentifiers: retryIdentifiers
        )
    }

    fileprivate func validate() throws {
        guard (1...Self.currentSchemaVersion).contains(schemaVersion) else {
            throw TransferJournalError.unsupportedEntryVersion(schemaVersion)
        }
        guard !operationKey.isEmpty else { throw TransferJournalError.emptyOperationKey }
        if mode == .copy && [.deleteRequested, .deleted, .deleteFailed].contains(state) {
            throw TransferJournalError.invalidState(state: state, mode: mode)
        }
        if state == .deleteFailed && (lastError?.isEmpty != false) {
            throw TransferJournalError.missingDeleteError
        }
        if state != .deleteFailed && lastError != nil {
            throw TransferJournalError.unexpectedError(state: state)
        }
        let resourceIDs = resources.map(\.sourceIdentifier)
        guard Set(resourceIDs).count == resourceIDs.count else { throw TransferJournalError.duplicateResourceIdentifier }
        try resources.forEach { try $0.validate() }
        let deletionIDs = deletionItems.map(\.sourceIdentifier)
        guard Set(deletionIDs).count == deletionIDs.count else { throw TransferJournalError.duplicateDeletionIdentifier }
        try deletionItems.forEach { try $0.validate() }
        let knownDeletionIDs = Set(deletionIDs)
        let attemptIDs = deletionAttempts.map(\.id)
        guard Set(attemptIDs).count == attemptIDs.count else {
            throw TransferJournalError.duplicateDeletionAttempt
        }
        try deletionAttempts.forEach { try $0.validate(knownDeletionIdentifiers: knownDeletionIDs) }
        guard deletionAttempts.filter({ $0.completedAt == nil }).count <= 1 else {
            throw TransferJournalError.deletionAttemptAlreadyActive
        }
        let hasActiveAttempt = deletionAttempts.contains { $0.completedAt == nil }
        guard !hasActiveAttempt || state == .deleteRequested else {
            throw TransferJournalError.inconsistentDeletionState(state)
        }
        switch state {
        case .planned, .staged, .finalized:
            guard deletionItems.allSatisfy({ $0.outcome == .notRequested }) else {
                throw TransferJournalError.inconsistentDeletionState(state)
            }
        case .deleteRequested:
            if !deletionItems.isEmpty {
                guard deletionItems.contains(where: { $0.outcome == .requested }) else {
                    throw TransferJournalError.inconsistentDeletionState(state)
                }
            }
        case .deleteFailed:
            guard !hasActiveAttempt,
                  deletionItems.allSatisfy({ $0.outcome != .requested }) else {
                throw TransferJournalError.inconsistentDeletionState(state)
            }
        case .deleted:
            guard !hasActiveAttempt,
                  deletionItems.allSatisfy({ $0.outcome == .deleted }) else {
                throw TransferJournalError.inconsistentDeletionState(state)
            }
        }
        let reconciliationIDs = sourceReconciliations.map(\.id)
        guard Set(reconciliationIDs).count == reconciliationIDs.count else {
            let duplicate = reconciliationIDs.first { id in
                reconciliationIDs.filter { $0 == id }.count > 1
            }!
            throw TransferJournalError.duplicateSourceReconciliation(duplicate)
        }
        try sourceReconciliations.forEach { try validate(reconciliation: $0) }
        if state == .finalized || state == .deleteRequested || state == .deleted || state == .deleteFailed {
            if !resources.isEmpty && resources.contains(where: { $0.state != .published }) {
                throw TransferJournalError.incompleteResourceManifest
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, operationKey, sourceIdentifier, destination, mode
        case resources, deletionItems, deletionAttempts, sourceReconciliations
        case state, lastError, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try container.decode(UUID.self, forKey: .id)
        sourceIdentifier = try container.decode(String.self, forKey: .sourceIdentifier)
        destination = try container.decode(URL.self, forKey: .destination)
        mode = try container.decode(TransferMode.self, forKey: .mode)
        resources = try container.decodeIfPresent([TransferJournalResource].self, forKey: .resources) ?? []
        deletionItems = try container.decodeIfPresent([TransferJournalDeletionItem].self, forKey: .deletionItems) ?? []
        deletionAttempts = try container.decodeIfPresent(
            [TransferJournalDeletionAttempt].self,
            forKey: .deletionAttempts
        ) ?? []
        sourceReconciliations = try container.decodeIfPresent(
            [TransferJournalSourceReconciliation].self,
            forKey: .sourceReconciliations
        ) ?? []
        state = try container.decode(TransferJournalState.self, forKey: .state)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        operationKey = try container.decodeIfPresent(String.self, forKey: .operationKey)
            ?? Self.makeOperationKey(sourceIdentifier: sourceIdentifier, destination: destination, mode: mode)
    }

    private var activeDeletionAttemptIndex: Int? {
        deletionAttempts.lastIndex(where: { $0.completedAt == nil })
    }

    private func validate(reconciliation: TransferJournalSourceReconciliation) throws {
        guard !reconciliation.sourceIdentity.isEmpty else {
            throw TransferJournalError.emptySourceIdentity
        }
        let identifiers = reconciliation.items.map(\.sourceIdentifier)
        let known = Set(deletionItems.map(\.sourceIdentifier))
        guard Set(identifiers) == known, Set(identifiers).count == identifiers.count else {
            throw TransferJournalError.incompleteSourceReconciliation
        }
        for item in reconciliation.items {
            guard !item.sourceIdentifier.isEmpty else {
                throw TransferJournalError.emptyDeletionIdentifier
            }
            if item.presence == .unavailable {
                guard item.detail?.isEmpty == false else {
                    throw TransferJournalError.missingSourcePresenceDetail(item.sourceIdentifier)
                }
            } else if item.detail != nil {
                throw TransferJournalError.unexpectedSourcePresenceDetail(item.sourceIdentifier)
            }
        }
    }
}

public enum TransferJournalError: Error, Equatable, Sendable {
    case duplicateEntry(UUID)
    case duplicateOperationKey(existingID: UUID)
    case entryNotFound(UUID)
    case resourceNotFound(String)
    case invalidTransition(from: TransferJournalState, to: TransferJournalState, mode: TransferMode)
    case invalidState(state: TransferJournalState, mode: TransferMode)
    case missingDeleteError
    case unexpectedError(state: TransferJournalState)
    case unsupportedJournalVersion(Int)
    case unsupportedEntryVersion(Int)
    case emptyOperationKey
    case emptyResourceIdentifier
    case emptyDeletionIdentifier
    case duplicateResourceIdentifier
    case duplicateDeletionIdentifier
    case invalidResourceManifest(String)
    case incompleteResourceManifest
    case missingDeletionItemError(String)
    case unexpectedDeletionItemError(String)
    case unknownDeletionIdentifiers([String])
    case overlappingDeletionOutcomes
    case emptyDeletionAttempt
    case duplicateDeletionAttemptIdentifier
    case invalidDeletionAttempt(UUID)
    case duplicateDeletionAttempt
    case deletionAttemptAlreadyActive
    case deletionAttemptNotActive(UUID)
    case incompleteDeletionOutcomes
    case reconciliationNotAllowed(TransferJournalState)
    case duplicateSourceReconciliation(UUID)
    case staleSourceReconciliation(UUID)
    case emptySourceIdentity
    case incompleteSourceReconciliation
    case sourcePresenceUnavailable
    case missingSourcePresenceDetail(String)
    case unexpectedSourcePresenceDetail(String)
    case confirmationPredatesReconciliation
    case outputReconciliationRequired
    case inconsistentDeletionState(TransferJournalState)
}

public enum DeletionRecoveryAction: Equatable, Sendable {
    case requestDeletion
    case verifyOutputsBeforeDeletion
    case reconcileBeforeRetry
}

public struct DeletionRecoveryItem: Equatable, Sendable {
    public let entry: TransferJournalEntry
    public let action: DeletionRecoveryAction
}

public enum ResourceReconciliationStatus: Equatable, Sendable {
    case verified
    case manifestIncomplete
    case missing
    case notRegularFile
    case byteCountMismatch(expected: UInt64, actual: UInt64)
    case sha256Mismatch(expected: String, actual: String)
}

public struct ResourceReconciliationItem: Equatable, Sendable {
    public let sourceIdentifier: String
    public let finalDestination: URL?
    public let status: ResourceReconciliationStatus
}

public struct OutputReconciliationReport: Equatable, Sendable {
    public let entryID: UUID
    public let resources: [ResourceReconciliationItem]
    public var allVerified: Bool {
        !resources.isEmpty && resources.allSatisfy { $0.status == .verified }
    }
}

private struct TransferJournalFile: Codable {
    static let currentVersion = 3
    let version: Int
    let entries: [TransferJournalEntry]
}

/// A durable asset-level journal. Each mutation is persisted atomically before
/// returning so callers can safely decide what work to resume after relaunch.
public actor TransferJournal {
    private let fileURL: URL
    private var entriesByID: [UUID: TransferJournalEntry]

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            let entries: [TransferJournalEntry]
            if let file = try? Self.decoder.decode(TransferJournalFile.self, from: data) {
                guard file.version == 2 || file.version == TransferJournalFile.currentVersion else {
                    throw TransferJournalError.unsupportedJournalVersion(file.version)
                }
                entries = file.entries
            } else {
                // Version 1 used a bare entry array. Decode it read-only and
                // migrate to the versioned envelope on the next mutation.
                entries = try Self.decoder.decode([TransferJournalEntry].self, from: data)
            }
            var indexed: [UUID: TransferJournalEntry] = [:]
            for entry in entries {
                try entry.validate()
                guard indexed[entry.id] == nil else { throw TransferJournalError.duplicateEntry(entry.id) }
                indexed[entry.id] = entry
            }
            entriesByID = indexed
        } else {
            entriesByID = [:]
        }
    }

    public func entries() -> [TransferJournalEntry] {
        entriesByID.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public func entry(id: UUID) -> TransferJournalEntry? { entriesByID[id] }

    public func entry(operationKey: String) -> TransferJournalEntry? {
        entriesByID.values.first { $0.operationKey == operationKey }
    }

    public func add(_ entry: TransferJournalEntry) throws {
        try entry.validate()
        guard entriesByID[entry.id] == nil else { throw TransferJournalError.duplicateEntry(entry.id) }
        if let existing = entriesByID.values.first(where: {
            $0.operationKey == entry.operationKey && Self.isInFlight($0)
        }) {
            throw TransferJournalError.duplicateOperationKey(existingID: existing.id)
        }
        entriesByID[entry.id] = entry
        do { try persist() }
        catch { entriesByID.removeValue(forKey: entry.id); throw error }
    }

    @discardableResult
    public func recordPublishedResource(
        id: UUID,
        sourceIdentifier: String,
        finalDestination: URL,
        verification: VerifiedTransfer,
        at date: Date = Date()
    ) throws -> TransferJournalEntry {
        try mutate(id: id) {
            try $0.recordPublishedResource(
                sourceIdentifier: sourceIdentifier,
                finalDestination: finalDestination,
                verification: verification,
                at: date
            )
        }
    }

    @discardableResult
    public func recordDeletionOutcomes(
        id: UUID,
        attemptID: UUID? = nil,
        deleted: Set<String> = [],
        failed: Set<String> = [],
        unresolved: Set<String> = [],
        error: String? = nil,
        at date: Date = Date()
    ) throws -> TransferJournalEntry {
        try mutate(id: id) {
            try $0.recordDeletionOutcomes(
                attemptID: attemptID,
                deleted: deleted,
                failed: failed,
                unresolved: unresolved,
                error: error,
                at: date
            )
        }
    }

    @discardableResult
    public func recordSourceReconciliation(
        id: UUID,
        reconciliation: TransferJournalSourceReconciliation
    ) throws -> TransferJournalEntry {
        try mutate(id: id) {
            try $0.appendSourceReconciliation(reconciliation)
        }
    }

    /// Begins deletion-only recovery only after exact outputs re-verify, the
    /// latest source observation is complete, and a fresh user confirmation
    /// postdates that observation. This persists the attempt before returning
    /// identifiers to any platform deleter.
    public func beginConfirmedDeletionRetry(
        id: UUID,
        reconciliationID: UUID,
        confirmation: DeletionRetryConfirmation,
        at date: Date = Date()
    ) throws -> DeletionRetryAuthorization {
        let outputReport = try reconcileOutputs(id: id)
        guard outputReport.allVerified else {
            throw TransferJournalError.outputReconciliationRequired
        }
        var authorization: DeletionRetryAuthorization?
        _ = try mutate(id: id) {
            authorization = try $0.beginConfirmedDeletionRetry(
                reconciliationID: reconciliationID,
                confirmation: confirmation,
                at: date
            )
        }
        return authorization!
    }

    @discardableResult
    public func completeDeletionAttempt(
        id: UUID,
        attemptID: UUID,
        report: DeletionExecutionReport,
        at date: Date = Date()
    ) throws -> TransferJournalEntry {
        try mutate(id: id) {
            try $0.completeDeletionAttempt(attemptID: attemptID, report: report, at: date)
        }
    }

    @discardableResult
    public func transition(
        id: UUID,
        to state: TransferJournalState,
        error: String? = nil,
        at date: Date = Date()
    ) throws -> TransferJournalEntry {
        try mutate(id: id) { try $0.transition(to: state, error: error, at: date) }
    }

    public func pendingDeletion() -> [TransferJournalEntry] {
        entriesByID.values
            .filter { $0.mode == .move && ($0.state == .finalized || $0.state == .deleteRequested || $0.state == .deleteFailed) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public func deletionRecoveryPlan() -> [DeletionRecoveryItem] {
        pendingDeletion().map { entry in
            DeletionRecoveryItem(
                entry: entry,
                action: entry.state == .finalized
                    && entry.schemaVersion >= 2
                    && !entry.resources.isEmpty
                    ? .verifyOutputsBeforeDeletion
                    : .reconcileBeforeRetry
            )
        }
    }

    /// Re-verifies the exact durable output receipts before a recovery flow may
    /// offer the first deletion request. This never mutates source or destination.
    public func reconcileOutputs(id: UUID) throws -> OutputReconciliationReport {
        guard let entry = entriesByID[id] else { throw TransferJournalError.entryNotFound(id) }
        let items = try entry.resources.map { resource -> ResourceReconciliationItem in
            guard resource.state == .published,
                  let finalDestination = resource.finalDestination,
                  let expectedByteCount = resource.verifiedByteCount,
                  let expectedSHA256 = resource.verifiedSHA256 else {
                return ResourceReconciliationItem(
                    sourceIdentifier: resource.sourceIdentifier,
                    finalDestination: resource.finalDestination,
                    status: .manifestIncomplete
                )
            }
            guard FileManager.default.fileExists(atPath: finalDestination.path) else {
                return ResourceReconciliationItem(
                    sourceIdentifier: resource.sourceIdentifier,
                    finalDestination: finalDestination,
                    status: .missing
                )
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: finalDestination.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                return ResourceReconciliationItem(
                    sourceIdentifier: resource.sourceIdentifier,
                    finalDestination: finalDestination,
                    status: .notRegularFile
                )
            }
            let actualByteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard actualByteCount == expectedByteCount else {
                return ResourceReconciliationItem(
                    sourceIdentifier: resource.sourceIdentifier,
                    finalDestination: finalDestination,
                    status: .byteCountMismatch(expected: expectedByteCount, actual: actualByteCount)
                )
            }
            let actualSHA256 = try Self.sha256(of: finalDestination)
            guard actualSHA256 == expectedSHA256.lowercased() else {
                return ResourceReconciliationItem(
                    sourceIdentifier: resource.sourceIdentifier,
                    finalDestination: finalDestination,
                    status: .sha256Mismatch(expected: expectedSHA256.lowercased(), actual: actualSHA256)
                )
            }
            return ResourceReconciliationItem(
                sourceIdentifier: resource.sourceIdentifier,
                finalDestination: finalDestination,
                status: .verified
            )
        }
        return OutputReconciliationReport(entryID: id, resources: items)
    }

    private func mutate(
        id: UUID,
        _ body: (inout TransferJournalEntry) throws -> Void
    ) throws -> TransferJournalEntry {
        guard var entry = entriesByID[id] else { throw TransferJournalError.entryNotFound(id) }
        let previous = entry
        try body(&entry)
        try entry.validate()
        entriesByID[id] = entry
        do { try persist() }
        catch { entriesByID[id] = previous; throw error }
        return entry
    }

    private func persist() throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ordered = entriesByID.values.sorted { $0.id.uuidString < $1.id.uuidString }
        let file = TransferJournalFile(version: TransferJournalFile.currentVersion, entries: ordered)
        try Self.encoder.encode(file).write(to: fileURL, options: .atomic)
    }

    private static func isInFlight(_ entry: TransferJournalEntry) -> Bool {
        switch entry.state {
        case .planned, .staged, .deleteRequested, .deleteFailed:
            return true
        case .finalized:
            return entry.mode == .move
        case .deleted:
            return false
        }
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

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Runs a deletion-only recovery attempt. The user confirmation and durable
/// attempt are recorded before `delete` is invoked, and the closure receives
/// only source identifiers that the latest authoritative observation found.
public struct ConfirmedDeletionRetryExecutor: Sendable {
    private let journal: TransferJournal

    public init(journal: TransferJournal) {
        self.journal = journal
    }

    @discardableResult
    public func execute(
        entryID: UUID,
        reconciliationID: UUID,
        confirmation: DeletionRetryConfirmation,
        delete: @escaping @Sendable ([String]) async throws -> DeletionExecutionReport
    ) async throws -> TransferJournalEntry {
        let authorization = try await journal.beginConfirmedDeletionRetry(
            id: entryID,
            reconciliationID: reconciliationID,
            confirmation: confirmation
        )
        guard let attemptID = authorization.attemptID else {
            guard let resolved = await journal.entry(id: entryID) else {
                throw TransferJournalError.entryNotFound(entryID)
            }
            return resolved
        }

        let report: DeletionExecutionReport
        do {
            report = try await delete(authorization.sourceIdentifiers)
        } catch {
            report = DeletionExecutionReport(
                unresolved: Set(authorization.sourceIdentifiers),
                error: String(describing: error)
            )
        }
        return try await journal.completeDeletionAttempt(
            id: entryID,
            attemptID: attemptID,
            report: report
        )
    }
}
