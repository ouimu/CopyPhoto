import XCTest
@testable import CopyPhotoCore

final class StartRoutingTests: XCTestCase {
    func testDestinationVolumeDoesNotChangeExplicitDeviceSource() throws {
        let destinations = [
            URL(fileURLWithPath: "/Users/test/Pictures"),
            URL(fileURLWithPath: "/Volumes/External/Backup"),
            URL(fileURLWithPath: "/Volumes/Network Share/Photos")
        ]

        for destination in destinations {
            let route = try TransferStartRouter.route(
                source: .connectedDevice,
                destination: .ready(destination)
            )
            XCTAssertEqual(route.source, .connectedDevice)
            XCTAssertEqual(route.destination, destination)
        }
    }

    func testDestinationVolumeDoesNotChangeExplicitPhotosSource() throws {
        let destination = URL(fileURLWithPath: "/Volumes/iCloud-like-name/Backup")
        let route = try TransferStartRouter.route(
            source: .photosLibrary,
            destination: .ready(destination)
        )
        XCTAssertEqual(route.source, .photosLibrary)
    }

    func testSecurityScopeFailureIsDestinationSpecificAndActionable() {
        assertRouteError(
            source: .connectedDevice,
            destination: .securityScopeDenied,
            expected: .destinationSecurityScopeDenied,
            messageContains: "Choose the folder again"
        )
    }

    func testInvalidBookmarkTellsUserToRenewDestinationAccess() {
        assertRouteError(
            source: .photosLibrary,
            destination: .bookmarkCouldNotBeResolved,
            expected: .destinationBookmarkInvalid,
            messageContains: "renew access"
        )
    }

    func testMissingSavedDestinationIsNotReportedAsSourceUnavailable() {
        assertRouteError(
            source: .connectedDevice,
            destination: .savedBookmarkMissing,
            expected: .savedDestinationMissing,
            messageContains: "destination"
        )
    }

    private func assertRouteError(
        source: TransferSourceKind,
        destination: DestinationAccessState,
        expected: TransferStartError,
        messageContains fragment: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try TransferStartRouter.route(source: source, destination: destination)
            XCTFail("Expected routing to fail", file: file, line: line)
        } catch let error as TransferStartError {
            XCTAssertEqual(error, expected, file: file, line: line)
            XCTAssertTrue(
                error.localizedDescription.localizedCaseInsensitiveContains(fragment),
                "Expected '\(error.localizedDescription)' to contain '\(fragment)'",
                file: file,
                line: line
            )
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }
}
