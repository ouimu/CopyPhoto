import CopyPhotoCore
import XCTest
@testable import CopyPhotoPlatform

private actor BlockingWriterState {
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var isReleased = false

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func markStartedAndWaitForRelease() async {
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        if isReleased { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private struct BlockingWriter: StagedResource {
    let state: BlockingWriterState
    let bytes: Data

    func write(to url: URL) async throws {
        await state.markStartedAndWaitForRelease()
        try bytes.write(to: url)
    }
}

private struct BytesWriter: StagedResource {
    let bytes: Data
    func write(to url: URL) async throws { try bytes.write(to: url) }
}

private struct TimestampedWriter: StagedResource {
    let bytes: Data
    let modificationDate: Date

    func write(to url: URL) async throws {
        try bytes.write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: modificationDate],
            ofItemAtPath: url.path
        )
    }
}

private enum FakeDeleteError: Error { case rejected }

private actor RecordingDeleter: ConnectedDeviceDeleting {
    private(set) var calls = 0
    private(set) var requestedIdentifiers: [[String]] = []
    let shouldFail: Bool
    let report: ConnectedDeviceDeleteReport?

    init(shouldFail: Bool = false, report: ConnectedDeviceDeleteReport? = nil) {
        self.shouldFail = shouldFail
        self.report = report
    }

    func deleteItems(
        deviceIdentifier: String,
        sourceIdentifiers: [String]
    ) async throws -> ConnectedDeviceDeleteReport {
        calls += 1
        requestedIdentifiers.append(sourceIdentifiers)
        if shouldFail { throw FakeDeleteError.rejected }
        return report ?? ConnectedDeviceDeleteReport(
            deletedItemIDs: Set(sourceIdentifiers),
            failedItemIDs: []
        )
    }
}

final class ConnectedDeviceTransferCoordinatorTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCancellationDuringDeviceWriteNeverPublishesOrDeletesSource() async throws {
        let directory = try temporaryDirectory()
        let state = BlockingWriterState()
        let deleter = RecordingDeleter()
        let journal = try TransferJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "item-1",
            resources: [
                ConnectedDeviceTransferResource(
                    sourceIdentifier: "item-1",
                    originalFilename: "IMG_0001.HEIC",
                    expectedByteCount: 5,
                    writer: BlockingWriter(state: state, bytes: Data("photo".utf8))
                )
            ]
        )

        let task = Task {
            try await coordinator.transfer(
                asset: asset,
                to: directory,
                policy: .replace,
                mode: .move
            )
        }
        await state.waitUntilStarted()
        task.cancel()
        await state.release()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation wins over a late platform write callback.
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("IMG_0001.HEIC").path))
        let deletionCalls = await deleter.calls
        XCTAssertEqual(deletionCalls, 0)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
        let entries = await journal.entries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.state, .planned)
    }

    func testMoveDeletesExactlyOnceAfterEveryResourcePublishes() async throws {
        let directory = try temporaryDirectory()
        let deleter = RecordingDeleter()
        let journal = try TransferJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "asset-1",
            resources: [
                ConnectedDeviceTransferResource(
                    sourceIdentifier: "still",
                    originalFilename: "IMG_0001.HEIC",
                    expectedByteCount: 5,
                    writer: BytesWriter(bytes: Data("still".utf8))
                ),
                ConnectedDeviceTransferResource(
                    sourceIdentifier: "motion",
                    originalFilename: "IMG_0001.MOV",
                    expectedByteCount: 6,
                    writer: BytesWriter(bytes: Data("motion".utf8))
                )
            ]
        )

        let result = try await coordinator.transfer(
            asset: asset,
            to: directory,
            policy: .replace,
            mode: .move
        )

        XCTAssertEqual(result.resourceOutcomes, [.copied, .copied])
        XCTAssertEqual(result.deletion, .deleted)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("IMG_0001.HEIC")), Data("still".utf8))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("IMG_0001.MOV")), Data("motion".utf8))
        let calls = await deleter.calls
        let requests = await deleter.requestedIdentifiers
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(requests, [["still", "motion"]])
        let journalEntry = await journal.entry(id: try XCTUnwrap(result.journalEntryID))
        XCTAssertEqual(journalEntry?.state, .deleted)
    }

    func testAssetLevelSkipNeverWritesOrDeletesAndPreservesExistingFile() async throws {
        let directory = try temporaryDirectory()
        let existing = directory.appendingPathComponent("IMG_0001.HEIC")
        try Data("old".utf8).write(to: existing)
        let oldDate = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: existing.path)
        let deleter = RecordingDeleter()
        let journal = try TransferJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "asset-1",
            resources: [ConnectedDeviceTransferResource(
                sourceIdentifier: "still",
                originalFilename: "IMG_0001.HEIC",
                writer: BytesWriter(bytes: Data("new".utf8))
            )]
        )

        let result = try await coordinator.transfer(asset: asset, to: directory, policy: .skip, mode: .move)

        XCTAssertEqual(result.disposition, .skipped)
        XCTAssertEqual(result.deletion, .notRequested)
        XCTAssertEqual(try Data(contentsOf: existing), Data("old".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: existing.path)
        XCTAssertEqual((attributes[.modificationDate] as? Date)?.timeIntervalSince1970, oldDate.timeIntervalSince1970)
        let deletionCalls = await deleter.calls
        let journalEntries = await journal.entries()
        XCTAssertEqual(deletionCalls, 0)
        XCTAssertTrue(journalEntries.isEmpty)
    }

    func testAllExistingAssetsAreReportedSkippedAndCreateNoJournalReceipts() async throws {
        let directory = try temporaryDirectory()
        try Data("existing-1".utf8).write(to: directory.appendingPathComponent("IMG_0001.JPG"))
        try Data("existing-2".utf8).write(to: directory.appendingPathComponent("IMG_0002.MOV"))
        let deleter = RecordingDeleter()
        let journal = try TransferJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let assets = [
            ConnectedDeviceTransferAsset(
                deviceIdentifier: "device-1",
                sourceIdentifier: "asset-1",
                resources: [ConnectedDeviceTransferResource(
                    sourceIdentifier: "item-1",
                    originalFilename: "IMG_0001.JPG",
                    writer: BytesWriter(bytes: Data("source-1".utf8))
                )]
            ),
            ConnectedDeviceTransferAsset(
                deviceIdentifier: "device-1",
                sourceIdentifier: "asset-2",
                resources: [ConnectedDeviceTransferResource(
                    sourceIdentifier: "item-2",
                    originalFilename: "IMG_0002.MOV",
                    writer: BytesWriter(bytes: Data("source-2".utf8))
                )]
            )
        ]

        let results = try await coordinator.transfer(
            assets: assets,
            to: directory,
            policy: .skip,
            mode: .copy
        )

        XCTAssertEqual(results.map(\.disposition), [.skipped, .skipped])
        let journalEntries = await journal.entries()
        let deletionCalls = await deleter.calls
        XCTAssertTrue(journalEntries.isEmpty)
        XCTAssertEqual(deletionCalls, 0)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("IMG_0001.JPG")), Data("existing-1".utf8))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("IMG_0002.MOV")), Data("existing-2".utf8))
    }

    func testCopiedOutputCanKeepOldSourceTimestampWhileJournalProvesRecentPublish() async throws {
        let directory = try temporaryDirectory()
        let sourceDate = Date(timeIntervalSince1970: 1_600_000_000)
        let deleter = RecordingDeleter()
        let journal = try TransferJournal(fileURL: directory.appendingPathComponent("journal.json"))
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "asset-old-date",
            resources: [ConnectedDeviceTransferResource(
                sourceIdentifier: "item-old-date",
                originalFilename: "OLD_CAPTURE.JPG",
                expectedByteCount: 5,
                writer: TimestampedWriter(bytes: Data("photo".utf8), modificationDate: sourceDate)
            )]
        )

        let result = try await coordinator.transfer(
            asset: asset,
            to: directory,
            policy: .skip,
            mode: .copy
        )

        XCTAssertEqual(result.disposition, .transferred)
        let output = directory.appendingPathComponent("OLD_CAPTURE.JPG")
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        XCTAssertEqual(
            (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
            sourceDate.timeIntervalSince1970
        )
        let entryID = try XCTUnwrap(result.journalEntryID)
        let entryValue = await journal.entry(id: entryID)
        let entry = try XCTUnwrap(entryValue)
        XCTAssertEqual(entry.state, .finalized)
        XCTAssertEqual(entry.resources.first?.finalDestination, output)
        XCTAssertEqual(entry.resources.first?.verifiedByteCount, 5)
        XCTAssertNotNil(entry.resources.first?.verifiedSHA256)
    }

    func testDeletionFailureIsDurableCopiedButNotDeletedResult() async throws {
        let directory = try temporaryDirectory()
        let deleter = RecordingDeleter(shouldFail: true)
        let journalURL = directory.appendingPathComponent("journal.json")
        let journal = try TransferJournal(fileURL: journalURL)
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "asset-1",
            resources: [ConnectedDeviceTransferResource(
                sourceIdentifier: "item-1",
                originalFilename: "IMG_0001.HEIC",
                writer: BytesWriter(bytes: Data("photo".utf8))
            )]
        )

        let result = try await coordinator.transfer(asset: asset, to: directory, policy: .replace, mode: .move)

        guard case .failed = result.deletion else { return XCTFail("Expected copied-but-not-deleted result") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("IMG_0001.HEIC").path))
        let relaunched = try TransferJournal(fileURL: journalURL)
        let recovered = await relaunched.entry(id: try XCTUnwrap(result.journalEntryID))
        XCTAssertEqual(recovered?.state, .deleteFailed)
        XCTAssertFalse(recovered?.lastError?.isEmpty ?? true)
        let recoveryPlan = await relaunched.deletionRecoveryPlan()
        XCTAssertEqual(recoveryPlan.first?.action, .reconcileBeforeRetry)
    }

    func testPartialDeletionPersistsPerItemOutcomesAndRequiresReconciliation() async throws {
        let directory = try temporaryDirectory()
        let deleter = RecordingDeleter(report: ConnectedDeviceDeleteReport(
            deletedItemIDs: ["still"],
            failedItemIDs: ["motion"]
        ))
        let journalURL = directory.appendingPathComponent("journal.json")
        let journal = try TransferJournal(fileURL: journalURL)
        let coordinator = ConnectedDeviceTransferCoordinator(deleter: deleter, journal: journal)
        let asset = ConnectedDeviceTransferAsset(
            deviceIdentifier: "device-1",
            sourceIdentifier: "asset-1",
            resources: [
                ConnectedDeviceTransferResource(
                    sourceIdentifier: "still",
                    originalFilename: "IMG_0001.HEIC",
                    writer: BytesWriter(bytes: Data("still".utf8))
                ),
                ConnectedDeviceTransferResource(
                    sourceIdentifier: "motion",
                    originalFilename: "IMG_0001.MOV",
                    writer: BytesWriter(bytes: Data("motion".utf8))
                )
            ]
        )

        let result = try await coordinator.transfer(
            asset: asset,
            to: directory,
            policy: .replace,
            mode: .move
        )
        guard case .failed = result.deletion else { return XCTFail("Expected partial deletion failure") }
        let entryID = try XCTUnwrap(result.journalEntryID)
        let entryValue = await journal.entry(id: entryID)
        let entry = try XCTUnwrap(entryValue)
        XCTAssertEqual(entry.state, .deleteFailed)
        let outcomes = Dictionary(uniqueKeysWithValues: entry.deletionItems.map { ($0.sourceIdentifier, $0.outcome) })
        XCTAssertEqual(outcomes["still"], .deleted)
        XCTAssertEqual(outcomes["motion"], .failed)
        let recoveryPlan = await journal.deletionRecoveryPlan()
        XCTAssertEqual(recoveryPlan.first?.action, .reconcileBeforeRetry)
    }
}
