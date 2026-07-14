import XCTest
@testable import CopyPhotoCore

final class JournalTests: XCTestCase {
    private struct LegacyEntry: Codable {
        let id: UUID
        let sourceIdentifier: String
        let destination: URL
        let mode: TransferMode
        let state: TransferJournalState
        let lastError: String?
        let updatedAt: Date
    }

    private func journalURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("journal.json")
    }

    func testMoveStateMachineRequiresFinalizationBeforeDeletion() throws {
        var entry = TransferJournalEntry(
            sourceIdentifier: "photos:1",
            destination: URL(fileURLWithPath: "/tmp/photo.heic"),
            mode: .move
        )

        XCTAssertThrowsError(try entry.transition(to: .deleteRequested))
        try entry.transition(to: .staged)
        try entry.transition(to: .finalized)
        try entry.transition(to: .deleteRequested)
        try entry.transition(to: .deleted)
        XCTAssertEqual(entry.state, .deleted)
        XCTAssertThrowsError(try entry.transition(to: .deleteRequested))
    }

    func testCopyCanNeverRequestSourceDeletion() throws {
        var entry = TransferJournalEntry(
            sourceIdentifier: "device:1",
            destination: URL(fileURLWithPath: "/tmp/video.mov"),
            mode: .copy
        )
        try entry.transition(to: .staged)
        try entry.transition(to: .finalized)
        XCTAssertThrowsError(try entry.transition(to: .deleteRequested))
    }

    func testDeleteFailureRequiresReasonAndCannotBlindRetry() throws {
        var entry = TransferJournalEntry(
            sourceIdentifier: "device:2",
            destination: URL(fileURLWithPath: "/tmp/video.mov"),
            mode: .move
        )
        try entry.transition(to: .staged)
        try entry.transition(to: .finalized)
        try entry.transition(to: .deleteRequested)
        XCTAssertThrowsError(try entry.transition(to: .deleteFailed))
        try entry.transition(to: .deleteFailed, error: "Device disconnected")
        XCTAssertEqual(entry.lastError, "Device disconnected")
        XCTAssertThrowsError(try entry.transition(to: .deleteRequested))
        XCTAssertEqual(entry.lastError, "Device disconnected")
    }

    func testJournalPersistsAndRecoversPendingDeletionWithoutReexport() async throws {
        let url = try journalURL()
        let id = UUID()
        let journal = try TransferJournal(fileURL: url)
        try await journal.add(TransferJournalEntry(
            id: id,
            sourceIdentifier: "photos:asset",
            destination: URL(fileURLWithPath: "/tmp/final.jpg"),
            mode: .move
        ))
        _ = try await journal.transition(id: id, to: .staged)
        _ = try await journal.transition(id: id, to: .finalized)

        let relaunched = try TransferJournal(fileURL: url)
        let pending = await relaunched.pendingDeletion()
        XCTAssertEqual(pending.map(\.id), [id])
        XCTAssertEqual(pending.first?.state, .finalized)
    }

    func testRepeatedTransitionIsIdempotent() async throws {
        let url = try journalURL()
        let id = UUID()
        let journal = try TransferJournal(fileURL: url)
        try await journal.add(TransferJournalEntry(
            id: id,
            sourceIdentifier: "photos:asset",
            destination: URL(fileURLWithPath: "/tmp/final.jpg"),
            mode: .move
        ))
        _ = try await journal.transition(id: id, to: .staged)
        _ = try await journal.transition(id: id, to: .staged)
        let recovered = await journal.entry(id: id)
        XCTAssertEqual(recovered?.state, .staged)
    }

    func testRecoveryPlanNeverBlindlyRetriesAmbiguousDeletion() async throws {
        let journal = try TransferJournal(fileURL: journalURL())
        let finalizedID = UUID()
        let requestedID = UUID()
        let failedID = UUID()

        for id in [finalizedID, requestedID, failedID] {
            try await journal.add(TransferJournalEntry(
                id: id,
                sourceIdentifier: "photos:\(id)",
                destination: URL(fileURLWithPath: "/tmp/final.jpg"),
                mode: .move
            ))
            _ = try await journal.transition(id: id, to: .staged)
            _ = try await journal.transition(id: id, to: .finalized)
        }
        _ = try await journal.transition(id: requestedID, to: .deleteRequested)
        _ = try await journal.transition(id: failedID, to: .deleteRequested)
        _ = try await journal.transition(id: failedID, to: .deleteFailed, error: "Disconnected")

        let plan = await journal.deletionRecoveryPlan()
        let actions = Dictionary(uniqueKeysWithValues: plan.map { ($0.entry.id, $0.action) })
        XCTAssertEqual(actions[finalizedID], .reconcileBeforeRetry)
        XCTAssertEqual(actions[requestedID], .reconcileBeforeRetry)
        XCTAssertEqual(actions[failedID], .reconcileBeforeRetry)
    }

    func testJournalRejectsConstructedCopyEntryAlreadyInDeletionState() async throws {
        let journal = try TransferJournal(fileURL: journalURL())
        let invalid = TransferJournalEntry(
            sourceIdentifier: "photos:invalid",
            destination: URL(fileURLWithPath: "/tmp/final.jpg"),
            mode: .copy,
            state: .deleteRequested
        )
        do {
            try await journal.add(invalid)
            XCTFail("Expected invalid state to be rejected")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .invalidState(state: .deleteRequested, mode: .copy))
        }
        let entries = await journal.entries()
        XCTAssertTrue(entries.isEmpty)
    }

    func testJournalRejectsDeleteFailureWithoutDurableReason() async throws {
        let journal = try TransferJournal(fileURL: journalURL())
        let invalid = TransferJournalEntry(
            sourceIdentifier: "device:invalid",
            destination: URL(fileURLWithPath: "/tmp/final.jpg"),
            mode: .move,
            state: .deleteFailed
        )
        do {
            try await journal.add(invalid)
            XCTFail("Expected missing error to be rejected")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .missingDeleteError)
        }
    }

    func testVersionedManifestPersistsExactVerifiedResources() async throws {
        let url = try journalURL()
        let firstDestination = URL(fileURLWithPath: "/tmp/IMG_0001.HEIC")
        let secondDestination = URL(fileURLWithPath: "/tmp/IMG_0001.MOV")
        let entry = TransferJournalEntry(
            sourceIdentifier: "photos:live-photo",
            destination: URL(fileURLWithPath: "/tmp"),
            mode: .move,
            resources: [
                TransferJournalResource(
                    sourceIdentifier: "still",
                    originalFilename: "IMG_0001.HEIC",
                    plannedDestination: firstDestination,
                    expectedByteCount: 5
                ),
                TransferJournalResource(
                    sourceIdentifier: "motion",
                    originalFilename: "IMG_0001.MOV",
                    plannedDestination: secondDestination,
                    expectedByteCount: 6
                )
            ],
            deletionIdentifiers: ["photos:live-photo"]
        )
        let journal = try TransferJournal(fileURL: url)
        try await journal.add(entry)
        try await journal.recordPublishedResource(
            id: entry.id,
            sourceIdentifier: "still",
            finalDestination: firstDestination,
            verification: VerifiedTransfer(outcome: .copied, byteCount: 5, sha256: "aaaa")
        )
        _ = try await journal.transition(id: entry.id, to: .staged)
        do {
            _ = try await journal.transition(id: entry.id, to: .finalized)
            XCTFail("Expected incomplete manifest rejection")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .incompleteResourceManifest)
        }
        try await journal.recordPublishedResource(
            id: entry.id,
            sourceIdentifier: "motion",
            finalDestination: secondDestination,
            verification: VerifiedTransfer(outcome: .replaced, byteCount: 6, sha256: "bbbb")
        )
        _ = try await journal.transition(id: entry.id, to: .finalized)

        let relaunched = try TransferJournal(fileURL: url)
        let recoveredValue = await relaunched.entry(id: entry.id)
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.schemaVersion, 3)
        XCTAssertEqual(recovered.resources.map(\.finalDestination), [firstDestination, secondDestination])
        XCTAssertEqual(recovered.resources.map(\.verifiedByteCount), [5, 6])
        XCTAssertEqual(recovered.resources.map(\.verifiedSHA256), ["aaaa", "bbbb"])
        XCTAssertEqual(recovered.resources.map(\.outcome), [.copied, .replaced])

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, 3)
    }

    func testLegacyBareArrayLoadsButRequiresReconciliationBeforeDeletion() async throws {
        let url = try journalURL()
        let id = UUID()
        let legacy = LegacyEntry(
            id: id,
            sourceIdentifier: "photos:legacy",
            destination: URL(fileURLWithPath: "/tmp"),
            mode: .move,
            state: .finalized,
            lastError: nil,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([legacy]).write(to: url)

        let journal = try TransferJournal(fileURL: url)
        let recoveredValue = await journal.entry(id: id)
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.schemaVersion, 1)
        XCTAssertTrue(recovered.resources.isEmpty)
        let plan = await journal.deletionRecoveryPlan()
        XCTAssertEqual(plan.first?.action, .reconcileBeforeRetry)
    }

    func testUnknownFutureVersionFailsClosedWithoutRewritingFile() throws {
        let url = try journalURL()
        let original = Data(#"{"version":99,"entries":[]}"#.utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try TransferJournal(fileURL: url)) { error in
            XCTAssertEqual(error as? TransferJournalError, .unsupportedJournalVersion(99))
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testVersionTwoEnvelopeLoadsWithoutInventingRecoveryEvidence() async throws {
        let (url, _, entry) = try await finalizedMoveEntry(deletionIdentifiers: ["asset-a"])
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        root["version"] = 2
        var entries = try XCTUnwrap(root["entries"] as? [[String: Any]])
        entries[0]["schemaVersion"] = 2
        entries[0].removeValue(forKey: "deletionAttempts")
        entries[0].removeValue(forKey: "sourceReconciliations")
        root["entries"] = entries
        try JSONSerialization.data(withJSONObject: root).write(to: url)

        let journal = try TransferJournal(fileURL: url)
        let recoveredValue = await journal.entry(id: entry.id)
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.schemaVersion, 2)
        XCTAssertTrue(recovered.deletionAttempts.isEmpty)
        XCTAssertTrue(recovered.sourceReconciliations.isEmpty)
        let plan = await journal.deletionRecoveryPlan()
        XCTAssertEqual(plan.first?.action, .verifyOutputsBeforeDeletion)
    }

    func testStableOperationKeyBlocksDuplicateInFlightButAllowsCompletedJob() async throws {
        let url = try journalURL()
        let journal = try TransferJournal(fileURL: url)
        let first = TransferJournalEntry(
            sourceIdentifier: "device:item",
            destination: URL(fileURLWithPath: "/tmp/output"),
            mode: .move
        )
        let duplicate = TransferJournalEntry(
            sourceIdentifier: "device:item",
            destination: URL(fileURLWithPath: "/tmp/output"),
            mode: .move
        )
        XCTAssertEqual(first.operationKey, duplicate.operationKey)
        try await journal.add(first)
        do {
            try await journal.add(duplicate)
            XCTFail("Expected duplicate in-flight operation rejection")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .duplicateOperationKey(existingID: first.id))
        }
        _ = try await journal.transition(id: first.id, to: .staged)
        _ = try await journal.transition(id: first.id, to: .finalized)
        _ = try await journal.transition(id: first.id, to: .deleteRequested)
        _ = try await journal.transition(id: first.id, to: .deleted)
        try await journal.add(duplicate)
    }

    func testRecoveryReconcilesExactFinalPathBytesAndHash() async throws {
        let url = try journalURL()
        let directory = url.deletingLastPathComponent()
        let final = directory.appendingPathComponent("photo.jpg")
        try Data("hello".utf8).write(to: final)
        let entry = TransferJournalEntry(
            sourceIdentifier: "photos:reconcile",
            destination: directory,
            mode: .move,
            resources: [TransferJournalResource(
                sourceIdentifier: "resource-1",
                originalFilename: "photo.jpg",
                plannedDestination: final
            )],
            deletionIdentifiers: ["photos:reconcile"]
        )
        let journal = try TransferJournal(fileURL: url)
        try await journal.add(entry)
        try await journal.recordPublishedResource(
            id: entry.id,
            sourceIdentifier: "resource-1",
            finalDestination: final,
            verification: VerifiedTransfer(
                outcome: .copied,
                byteCount: 5,
                sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
            )
        )
        _ = try await journal.transition(id: entry.id, to: .staged)
        _ = try await journal.transition(id: entry.id, to: .finalized)

        let plan = await journal.deletionRecoveryPlan()
        XCTAssertEqual(plan.first?.action, .verifyOutputsBeforeDeletion)
        let verified = try await journal.reconcileOutputs(id: entry.id)
        XCTAssertTrue(verified.allVerified)

        try Data("HELLO".utf8).write(to: final)
        let changed = try await journal.reconcileOutputs(id: entry.id)
        XCTAssertFalse(changed.allVerified)
        guard case .sha256Mismatch = changed.resources.first?.status else {
            return XCTFail("Expected same-size content change to be detected")
        }
    }

    func testConfirmedRetryAppendsAttemptAndDeletesOnlyStillPresentTargets() async throws {
        let (url, journal, entry) = try await finalizedMoveEntry(
            deletionIdentifiers: ["asset-a", "asset-b"]
        )
        let initial = try await journal.transition(id: entry.id, to: .deleteRequested)
        let initialAttemptID = try XCTUnwrap(initial.deletionAttempts.last?.id)
        _ = try await journal.completeDeletionAttempt(
            id: entry.id,
            attemptID: initialAttemptID,
            report: DeletionExecutionReport(
                deleted: ["asset-a"],
                failed: ["asset-b"],
                error: "Device disconnected"
            )
        )

        let observedAt = Date(timeIntervalSince1970: 2_000)
        let reconciliation = TransferJournalSourceReconciliation(
            sourceIdentity: "photokit:system-photo-library",
            observedAt: observedAt,
            items: [
                TransferJournalSourcePresenceItem(sourceIdentifier: "asset-a", presence: .absent),
                TransferJournalSourcePresenceItem(sourceIdentifier: "asset-b", presence: .present)
            ]
        )
        _ = try await journal.recordSourceReconciliation(
            id: entry.id,
            reconciliation: reconciliation
        )

        let executor = ConfirmedDeletionRetryExecutor(journal: journal)
        let completed = try await executor.execute(
            entryID: entry.id,
            reconciliationID: reconciliation.id,
            confirmation: DeletionRetryConfirmation(
                confirmedAt: observedAt.addingTimeInterval(1)
            )
        ) { identifiers in
            XCTAssertEqual(identifiers, ["asset-b"])
            return DeletionExecutionReport(deleted: Set(identifiers))
        }

        XCTAssertEqual(completed.state, .deleted)
        XCTAssertEqual(completed.deletionAttempts.count, 2)
        XCTAssertEqual(completed.deletionAttempts[0].id, initialAttemptID)
        XCTAssertNotEqual(completed.deletionAttempts[1].id, initialAttemptID)
        XCTAssertEqual(completed.deletionAttempts[1].kind, .recovery)
        XCTAssertEqual(completed.deletionAttempts[1].requestedIdentifiers, ["asset-b"])
        XCTAssertEqual(completed.deletionItems.map(\.outcome), [.deleted, .deleted])

        let relaunched = try TransferJournal(fileURL: url)
        let recoveredValue = await relaunched.entry(id: entry.id)
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.deletionAttempts.map(\.id), completed.deletionAttempts.map(\.id))
        XCTAssertEqual(
            recovered.deletionAttempts.map(\.requestedIdentifiers),
            completed.deletionAttempts.map(\.requestedIdentifiers)
        )
        XCTAssertEqual(
            recovered.deletionAttempts.map { $0.outcomes.map(\.outcome) },
            completed.deletionAttempts.map { $0.outcomes.map(\.outcome) }
        )
        XCTAssertEqual(recovered.sourceReconciliations, [reconciliation])
    }

    func testAllSourcesAbsentResolvesWithoutCallingDeleter() async throws {
        let (_, journal, entry) = try await finalizedMoveEntry(
            deletionIdentifiers: ["asset-a", "asset-b"]
        )
        let observedAt = Date(timeIntervalSince1970: 3_000)
        let reconciliation = TransferJournalSourceReconciliation(
            sourceIdentity: "photokit:system-photo-library",
            observedAt: observedAt,
            items: ["asset-a", "asset-b"].map {
                TransferJournalSourcePresenceItem(sourceIdentifier: $0, presence: .absent)
            }
        )
        _ = try await journal.recordSourceReconciliation(
            id: entry.id,
            reconciliation: reconciliation
        )
        let executor = ConfirmedDeletionRetryExecutor(journal: journal)
        let completed = try await executor.execute(
            entryID: entry.id,
            reconciliationID: reconciliation.id,
            confirmation: DeletionRetryConfirmation(
                confirmedAt: observedAt.addingTimeInterval(1)
            )
        ) { _ in
            XCTFail("No deletion request is allowed when every source is already absent")
            return DeletionExecutionReport()
        }
        XCTAssertEqual(completed.state, .deleted)
        XCTAssertTrue(completed.deletionAttempts.isEmpty)
        XCTAssertEqual(completed.deletionItems.map(\.outcome), [.deleted, .deleted])
    }

    func testUnavailablePresenceAndChangedOutputBlockRetryBeforeDelete() async throws {
        let (_, journal, entry) = try await finalizedMoveEntry(
            deletionIdentifiers: ["asset-a"]
        )
        let unavailable = TransferJournalSourceReconciliation(
            sourceIdentity: "imagecapture:device",
            observedAt: Date(timeIntervalSince1970: 4_000),
            items: [TransferJournalSourcePresenceItem(
                sourceIdentifier: "asset-a",
                presence: .unavailable,
                detail: "Cross-session identity is not stable"
            )]
        )
        _ = try await journal.recordSourceReconciliation(id: entry.id, reconciliation: unavailable)
        let executor = ConfirmedDeletionRetryExecutor(journal: journal)
        do {
            _ = try await executor.execute(
                entryID: entry.id,
                reconciliationID: unavailable.id,
                confirmation: DeletionRetryConfirmation(
                    confirmedAt: unavailable.observedAt.addingTimeInterval(1)
                )
            ) { _ in
                XCTFail("Unavailable source presence must block deletion")
                return DeletionExecutionReport()
            }
            XCTFail("Expected source presence to fail closed")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .sourcePresenceUnavailable)
        }

        let final = try XCTUnwrap(entry.resources.first?.finalDestination)
        try Data("HELLO".utf8).write(to: final)
        let present = TransferJournalSourceReconciliation(
            sourceIdentity: "photokit:system-photo-library",
            observedAt: Date(timeIntervalSince1970: 5_000),
            items: [TransferJournalSourcePresenceItem(
                sourceIdentifier: "asset-a",
                presence: .present
            )]
        )
        _ = try await journal.recordSourceReconciliation(id: entry.id, reconciliation: present)
        do {
            _ = try await executor.execute(
                entryID: entry.id,
                reconciliationID: present.id,
                confirmation: DeletionRetryConfirmation(
                    confirmedAt: present.observedAt.addingTimeInterval(1)
                )
            ) { _ in
                XCTFail("Changed output must block deletion")
                return DeletionExecutionReport()
            }
            XCTFail("Expected output reconciliation failure")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .outputReconciliationRequired)
        }
    }

    func testLateOrDuplicateAttemptCompletionCannotOverwriteHistory() async throws {
        let (_, journal, entry) = try await finalizedMoveEntry(deletionIdentifiers: ["asset-a"])
        let requested = try await journal.transition(id: entry.id, to: .deleteRequested)
        let attemptID = try XCTUnwrap(requested.deletionAttempts.last?.id)
        _ = try await journal.completeDeletionAttempt(
            id: entry.id,
            attemptID: attemptID,
            report: DeletionExecutionReport(deleted: ["asset-a"])
        )
        do {
            _ = try await journal.completeDeletionAttempt(
                id: entry.id,
                attemptID: attemptID,
                report: DeletionExecutionReport(failed: ["asset-a"], error: "late callback")
            )
            XCTFail("A completed attempt must reject conflicting late callbacks")
        } catch let error as TransferJournalError {
            XCTAssertEqual(error, .deletionAttemptNotActive(attemptID))
        }
        let recoveredValue = await journal.entry(id: entry.id)
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.state, .deleted)
        XCTAssertEqual(recovered.deletionItems.map(\.outcome), [.deleted])
    }

    private func finalizedMoveEntry(
        deletionIdentifiers: [String]
    ) async throws -> (URL, TransferJournal, TransferJournalEntry) {
        let url = try journalURL()
        let final = url.deletingLastPathComponent().appendingPathComponent("verified-output.jpg")
        try Data("hello".utf8).write(to: final)
        let entry = TransferJournalEntry(
            sourceIdentifier: "photos:recovery",
            destination: final.deletingLastPathComponent(),
            mode: .move,
            resources: [TransferJournalResource(
                sourceIdentifier: "resource-1",
                originalFilename: final.lastPathComponent,
                plannedDestination: final
            )],
            deletionIdentifiers: deletionIdentifiers
        )
        let journal = try TransferJournal(fileURL: url)
        try await journal.add(entry)
        try await journal.recordPublishedResource(
            id: entry.id,
            sourceIdentifier: "resource-1",
            finalDestination: final,
            verification: VerifiedTransfer(
                outcome: .copied,
                byteCount: 5,
                sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
            )
        )
        _ = try await journal.transition(id: entry.id, to: .staged)
        let finalized = try await journal.transition(id: entry.id, to: .finalized)
        return (url, journal, finalized)
    }
}
