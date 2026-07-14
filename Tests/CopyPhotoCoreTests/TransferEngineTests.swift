import XCTest
@testable import CopyPhotoCore

private struct BytesResource: StagedResource {
    let bytes: Data
    var expectedByteCount: UInt64?
    var expectedSHA256: String?

    init(bytes: Data, expectedByteCount: UInt64? = nil, expectedSHA256: String? = nil) {
        self.bytes = bytes
        self.expectedByteCount = expectedByteCount
        self.expectedSHA256 = expectedSHA256
    }

    func write(to url: URL) async throws { try bytes.write(to: url) }
}

private struct DirectoryResource: StagedResource {
    func write(to url: URL) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
}

final class TransferEngineTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testSkipLeavesExistingBytesUnchanged() async throws {
        let output = try temporaryDirectory().appendingPathComponent("photo.jpg")
        try Data("old".utf8).write(to: output)
        let result = try await TransferEngine().transfer(BytesResource(bytes: Data("new".utf8)), to: output, policy: .skip)
        XCTAssertEqual(result, .skipped)
        XCTAssertEqual(try Data(contentsOf: output), Data("old".utf8))
    }

    func testReplacePublishesNewBytes() async throws {
        let output = try temporaryDirectory().appendingPathComponent("video.mov")
        try Data("old".utf8).write(to: output)
        let result = try await TransferEngine().transfer(BytesResource(bytes: Data("new".utf8)), to: output, policy: .replace)
        XCTAssertEqual(result, .replaced)
        XCTAssertEqual(try Data(contentsOf: output), Data("new".utf8))
    }

    func testRejectsEmptyStagingFileAndPreservesExistingFile() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("photo.heic")
        try Data("old".utf8).write(to: output)
        await XCTAssertThrowsErrorAsync {
            _ = try await TransferEngine().transfer(BytesResource(bytes: Data()), to: output, policy: .replace)
        }
        XCTAssertEqual(try Data(contentsOf: output), Data("old".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
    }

    func testReplaceRefusesToReplaceDirectory() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("important")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: output.appendingPathComponent("child"))

        await XCTAssertThrowsErrorAsync {
            _ = try await TransferEngine().transfer(
                BytesResource(bytes: Data("new".utf8)),
                to: output,
                policy: .replace
            )
        }
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("child")), Data("keep".utf8))
    }

    func testRejectsDirectoryProducedAsStagedOutput() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("photo.jpg")
        await XCTAssertThrowsErrorAsync {
            _ = try await TransferEngine().transfer(DirectoryResource(), to: output, policy: .replace)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
    }

    func testByteCountMismatchPreservesExistingFileAndCleansStaging() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("photo.jpg")
        try Data("old".utf8).write(to: output)

        do {
            _ = try await TransferEngine().transfer(
                BytesResource(bytes: Data("new".utf8), expectedByteCount: 99),
                to: output,
                policy: .replace
            )
            XCTFail("Expected byte-count verification to fail")
        } catch let error as TransferEngineError {
            XCTAssertEqual(error, .stagedOutputByteCountMismatch(expected: 99, actual: 3))
        }

        XCTAssertEqual(try Data(contentsOf: output), Data("old".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
    }

    func testSHA256MismatchDoesNotPublishNewFile() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("photo.jpg")
        let wrongDigest = String(repeating: "0", count: 64)

        do {
            _ = try await TransferEngine().transfer(
                BytesResource(bytes: Data("new".utf8), expectedSHA256: wrongDigest),
                to: output,
                policy: .replace
            )
            XCTFail("Expected SHA-256 verification to fail")
        } catch let error as TransferEngineError {
            guard case .stagedOutputSHA256Mismatch(let expected, let actual) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(expected, wrongDigest)
            XCTAssertEqual(actual.count, 64)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
    }

    func testMatchingSHA256PublishesVerifiedBytes() async throws {
        let directory = try temporaryDirectory()
        let output = directory.appendingPathComponent("photo.jpg")
        let bytes = Data("abc".utf8)
        let knownDigest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

        let result = try await TransferEngine().transfer(
            BytesResource(bytes: bytes, expectedByteCount: 3, expectedSHA256: knownDigest),
            to: output,
            policy: .replace
        )

        XCTAssertEqual(result, .copied)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    func testVerifiedReceiptDescribesPublishedDestinationBytes() async throws {
        let output = try temporaryDirectory().appendingPathComponent("asset.heic")
        let bytes = Data("published bytes".utf8)

        let receipt = try await TransferEngine().transferVerified(
            BytesResource(bytes: bytes),
            to: output,
            policy: .replace
        )

        XCTAssertEqual(receipt.outcome, .copied)
        XCTAssertEqual(receipt.byteCount, UInt64(bytes.count))
        XCTAssertEqual(
            receipt.sha256,
            "79917366a2d55364e0380eba79304f6c4aad8dfcfdc30a968dacaa1f9f9a78f3"
        )
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do { try await expression(); XCTFail("Expected error", file: file, line: line) }
    catch { }
}
