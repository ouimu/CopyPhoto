import Foundation
import ImageCaptureCore
import OSLog

public struct ConnectedDeviceMediaItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let byteCount: Int64
    public let creationDate: Date?
    public let uniformTypeIdentifier: String?
}

public enum ConnectedDeviceSessionError: Error, Equatable, Sendable {
    case alreadyOpen
    case sessionNotOpen
    case sessionClosed
    case accessRestricted
    case sessionOpenTimedOut
    case catalogUnavailable
    case catalogTimedOut(lastPercent: Int)
    case itemNotFound
    case downloadAlreadyInProgress
    case downloadedFileMissing
    case deleteNotSupported
    case deviceLocked
    case deleteFailed
}

public struct ConnectedDeviceDeleteReport: Equatable, Sendable {
    public let deletedItemIDs: Set<String>
    public let failedItemIDs: Set<String>
}

/// One open ImageCaptureCore camera session. The adapter deliberately keeps
/// download and deletion as separate operations: Move must download, verify and
/// publish through the transfer engine before `deleteVerifiedItems` is called.
@MainActor
public final class ConnectedDeviceSession: NSObject {
    private static let logger = Logger(
        subsystem: "com.copyphoto.app",
        category: "ConnectedDeviceSession"
    )
    private let device: ICCameraDevice
    private var filesByID: [String: ICCameraFile] = [:]
    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var pendingDownloadDirectory: URL?
    private var pendingDownloadFilename: String?
    private var isOpen = false
    private var isConnected = true
    private var catalogReadiness = DeviceCatalogReadiness()
    private var catalogIsComplete = false
    private var closeRequested = false
    private var openReadiness = DeviceSessionOpenReadiness()
    private var openFailure: Error?

    init(device: ICCameraDevice) {
        self.device = device
        super.init()
        device.delegate = self
    }

    public var isAccessRestricted: Bool { device.isAccessRestrictedAppleDevice }
    var canBeReusedBySource: Bool {
        isConnected && !closeRequested && openReadiness.state != .abandoned
    }

    /// Deletion is advertised only when the device is unlocked and supports
    /// deletion of individual files. Capability can change while connected, so
    /// it is checked again immediately before every delete request.
    public var canDeleteVerifiedItems: Bool {
        !device.isLocked
            && !device.isAccessRestrictedAppleDevice
            && device.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue)
    }

    public func openAndCatalog(
        progress: ((Int, Int) -> Void)? = nil
    ) async throws -> [ConnectedDeviceMediaItem] {
        if isOpen, catalogIsComplete { return refreshCatalog() }
        guard !isOpen, openReadiness.begin() else {
            throw ConnectedDeviceSessionError.alreadyOpen
        }
        // Request open even when ImageCapture currently reports Access
        // Restricted. Physical evidence and Apple's own Image Capture behavior
        // show that opening is what refreshes device state / enables the Trust
        // flow, and a complete catalog is unavailable before an open session.
        let openDeadline = Date().addingTimeInterval(DeviceSessionOpenReadiness.timeout)
        beginOpenRequest()
        do {
            try await waitForOpenSession(deadline: openDeadline)
            if device.isAccessRestrictedAppleDevice {
                try await waitForAccessRestrictionRemoval(deadline: openDeadline)
            }
        } catch {
            if error is CancellationError {
                Self.logger.notice("open/access wait cancelled")
            } else {
                Self.logger.error("open/access wait failed: \(String(describing: error), privacy: .public)")
            }
            openReadiness.abandon()
            requestCloseWithoutWaiting()
            throw error
        }

        do {
            try await waitForCompleteCatalog(progress: progress)
        } catch {
            if error is CancellationError {
                Self.logger.notice("catalog wait cancelled")
            } else {
                Self.logger.error("catalog wait failed: \(String(describing: error), privacy: .public)")
            }
            requestCloseWithoutWaiting()
            throw error
        }
        catalogIsComplete = true
        return refreshCatalog()
    }

    private func beginOpenRequest() {
        openFailure = nil
        catalogIsComplete = false
        closeRequested = false
        if device.hasOpenSession {
            isOpen = true
            _ = openReadiness.receiveOpenSuccess()
            Self.logger.info("open request skipped; device already has an open session")
            return
        }
        Self.logger.info(
            "open requested; accessRestricted=\(self.device.isAccessRestrictedAppleDevice, privacy: .public)"
        )
        requestOpenWithoutWaiting()
    }

    private func requestOpenWithoutWaiting() {
        device.requestOpenSession()
    }

    private func waitForOpenSession(deadline: Date) async throws {
        while true {
            try Task.checkCancellation()
            guard isConnected else { throw ConnectedDeviceSessionError.sessionClosed }
            if device.hasOpenSession {
                isOpen = true
                if openReadiness.state == .waiting { _ = openReadiness.receiveOpenSuccess() }
                return
            }
            if let openFailure {
                if Self.isTransientUnlockAmbiguity(openFailure) {
                    if openReadiness.shouldRetryAfterTransientFailure(
                        accessRestricted: device.isAccessRestrictedAppleDevice,
                        hasOpenSession: device.hasOpenSession
                    ) {
                        self.openFailure = nil
                        Self.logger.notice("retrying open once after transient -9943 and access refresh")
                        requestOpenWithoutWaiting()
                    }
                } else {
                    throw openFailure
                }
            }
            if isOpen, openReadiness.state == .opened { return }
            guard Date() < deadline else {
                Self.logger.error("open timed out")
                throw device.isAccessRestrictedAppleDevice
                    ? ConnectedDeviceSessionError.accessRestricted
                    : ConnectedDeviceSessionError.sessionOpenTimedOut
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func isTransientUnlockAmbiguity(_ error: Error) -> Bool {
        (error as NSError).code == -9943
    }

    private func closeLateOpenSession() {
        isOpen = false
        closeRequested = true
        device.requestCloseSession()
    }

    /// ImageCapture's imported async close can itself wait forever when its
    /// delegate callback is missing. Fire the delegate-style request and make
    /// this abandoned session terminal; AppModel obtains a fresh session for a
    /// retry, preventing a late callback from attaching to new work.
    private func requestCloseWithoutWaiting() {
        isOpen = false
        closeRequested = true
        device.requestCloseSession()
    }

    private func waitForAccessRestrictionRemoval(deadline: Date) async throws {
        while device.isAccessRestrictedAppleDevice {
            try Task.checkCancellation()
            guard isConnected else { throw ConnectedDeviceSessionError.sessionClosed }
            guard Date() < deadline else { throw ConnectedDeviceSessionError.accessRestricted }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Polling complements the delegate callback and closes the lost-event
    /// race: a callback delivered before this function is retained in
    /// `catalogReadiness`, while a percent that reaches 100 is independently
    /// authoritative. Zero/unknown progress is bounded rather than indefinite.
    private func waitForCompleteCatalog(progress: ((Int, Int) -> Void)?) async throws {
        let deadline = Date().addingTimeInterval(DeviceCatalogReadiness.largeCatalogTimeout)
        while true {
            try Task.checkCancellation()
            guard isOpen else { throw ConnectedDeviceSessionError.sessionClosed }
            let now = Date()
            let percent = Int(device.contentCatalogPercentCompleted)
            let mediaFileCount = device.mediaFiles?.count ?? 0
            progress?(percent, mediaFileCount)
            if catalogReadiness.hasStalledBeforeReady(
                percentCompleted: percent,
                mediaFileCount: mediaFileCount,
                now: now
            ) {
                Self.logger.error(
                    "catalog stalled before ready at \(percent, privacy: .public)%, files=\(mediaFileCount, privacy: .public)"
                )
                throw ConnectedDeviceSessionError.catalogTimedOut(lastPercent: percent)
            }
            if catalogReadiness.isStableComplete(
                percentCompleted: percent,
                mediaFileCount: mediaFileCount,
                now: now
            ) {
                Self.logger.info(
                    "catalog stabilized at \(percent, privacy: .public)%, files=\(mediaFileCount, privacy: .public)"
                )
                return
            }
            guard Date() < deadline else {
                Self.logger.error("catalog timed out at \(percent, privacy: .public)%")
                throw ConnectedDeviceSessionError.catalogTimedOut(lastPercent: percent)
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    public func close() {
        guard isOpen else { return }
        closeRequested = true
        device.requestCloseSession()
    }

    public var mediaItems: [ConnectedDeviceMediaItem] {
        filesByID.values.map(Self.describe).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Downloads exactly one file. `directory` must remain security-scoped for
    /// the complete async call when it is on an external/user-selected volume.
    /// The delete-after-download option is always false for Move safety.
    public func download(
        itemID: String,
        to directory: URL,
        filename: String
    ) async throws -> URL {
        guard isOpen else { throw ConnectedDeviceSessionError.sessionNotOpen }
        guard downloadContinuation == nil else {
            throw ConnectedDeviceSessionError.downloadAlreadyInProgress
        }
        guard let file = filesByID[itemID] else {
            throw ConnectedDeviceSessionError.itemNotFound
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                downloadContinuation = continuation
                pendingDownloadDirectory = directory
                pendingDownloadFilename = filename
                let options: [ICDownloadOption: Any] = [
                    .downloadsDirectoryURL: directory,
                    .saveAsFilename: filename,
                    .overwrite: false,
                    .deleteAfterSuccessfulDownload: false,
                    .sidecarFiles: false
                ]
                device.requestDownloadFile(
                    file,
                    options: options,
                    downloadDelegate: self,
                    didDownloadSelector: #selector(didDownloadFile(_:error:options:contextInfo:)),
                    contextInfo: nil
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingDownload()
            }
        }
    }

    private func cancelPendingDownload() {
        guard let continuation = downloadContinuation else { return }
        let directory = pendingDownloadDirectory
        let filename = pendingDownloadFilename
        downloadContinuation = nil
        pendingDownloadDirectory = nil
        pendingDownloadFilename = nil
        if let directory, let filename {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename))
        }
        continuation.resume(throwing: CancellationError())
    }

    /// Deletes only explicitly verified logical items and returns authoritative
    /// per-item results. Callers must not pass skipped, failed or unverified IDs.
    public func deleteVerifiedItems(itemIDs: Set<String>) async throws -> ConnectedDeviceDeleteReport {
        guard isOpen else { throw ConnectedDeviceSessionError.sessionNotOpen }
        guard !device.isAccessRestrictedAppleDevice else {
            throw ConnectedDeviceSessionError.accessRestricted
        }
        guard !device.isLocked else { throw ConnectedDeviceSessionError.deviceLocked }
        guard device.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue) else {
            throw ConnectedDeviceSessionError.deleteNotSupported
        }
        let files = try itemIDs.map { id in
            guard let file = filesByID[id] else {
                throw ConnectedDeviceSessionError.itemNotFound
            }
            return file
        }
        guard !files.isEmpty else {
            return ConnectedDeviceDeleteReport(deletedItemIDs: [], failedItemIDs: [])
        }

        return try await withCheckedThrowingContinuation { continuation in
            var failed = Set<String>()
            _ = device.requestDeleteFiles(files) { failures in
                failed.formUnion(failures.values.map(Self.itemID))
            } completion: { results, error in
                let successfulItems = results[.successful] ?? []
                let failedItems = results[.failed] ?? []
                failed.formUnion(failedItems.map(Self.itemID))
                let deleted = Set(successfulItems.map(Self.itemID))
                if error != nil && deleted.isEmpty && failed.isEmpty {
                    continuation.resume(throwing: ConnectedDeviceSessionError.deleteFailed)
                } else {
                    continuation.resume(returning: ConnectedDeviceDeleteReport(
                        deletedItemIDs: deleted,
                        failedItemIDs: failed
                    ))
                }
            }
        }
    }

    private func refreshCatalog() -> [ConnectedDeviceMediaItem] {
        // Apple defines `mediaFiles` as every image/movie/audio file on the
        // device without regard to its storage-folder hierarchy. It is the
        // authoritative flat source for CopyPhoto's flat destination; walking
        // `contents` as well would duplicate files from nested folders.
        let files = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        let supportedFiles = StableMediaCatalog.photosAndVideos(
            files,
            uniformTypeIdentifier: \ICCameraFile.uti,
            filename: { $0.name ?? "" }
        )
        let uniqueFiles = StableMediaCatalog.deduplicated(supportedFiles, identifier: Self.itemID)
        // Do not use Dictionary(uniqueKeysWithValues:): a malformed/repeated
        // device reference must be deduplicated rather than crashing the app.
        filesByID = uniqueFiles.reduce(into: [:]) { result, file in
            result[Self.itemID(file)] = file
        }
        return mediaItems
    }

    private static func itemID(_ item: ICCameraItem) -> String {
        if let path = item.fileSystemPath { return path }
        return "imagecapture-item:\(ObjectIdentifier(item).hashValue)"
    }

    private static func describe(_ file: ICCameraFile) -> ConnectedDeviceMediaItem {
        ConnectedDeviceMediaItem(
            id: itemID(file),
            name: file.name ?? "Untitled",
            byteCount: Int64(file.fileSize),
            creationDate: file.creationDate,
            uniformTypeIdentifier: file.uti
        )
    }

    @objc public func didDownloadFile(
        _ file: ICCameraFile,
        error: Error?,
        options: [String: Any],
        contextInfo: UnsafeMutableRawPointer?
    ) {
        guard let continuation = downloadContinuation else { return }
        downloadContinuation = nil
        let directory = pendingDownloadDirectory
        pendingDownloadFilename = nil
        pendingDownloadDirectory = nil
        if let error {
            continuation.resume(throwing: error)
            return
        }
        guard let directory,
              let name = options[ICDownloadOption.savedFilename.rawValue] as? String else {
            continuation.resume(throwing: ConnectedDeviceSessionError.downloadedFileMissing)
            return
        }
        let output = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: output.path) else {
            continuation.resume(throwing: ConnectedDeviceSessionError.downloadedFileMissing)
            return
        }
        continuation.resume(returning: output)
    }

    private func removeLateCancelledDownload(options: [String: Any]) {
        guard let directory = options[ICDownloadOption.downloadsDirectoryURL.rawValue] as? URL,
              let name = options[ICDownloadOption.savedFilename.rawValue] as? String else {
            return
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
}

@MainActor
extension ConnectedDeviceSession: @preconcurrency ICCameraDeviceDelegate {
    public func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error {
            Self.logger.error("open callback error: \(String(describing: error), privacy: .public)")
            if openReadiness.state == .waiting { openFailure = error }
            return
        }
        Self.logger.info("open callback completed")
        isOpen = true
        if openReadiness.receiveOpenSuccess() == .closeLateSession {
            // A success delivered after timeout/cancellation belongs to the
            // abandoned attempt. Close it; never attach it to a later retry.
            closeLateOpenSession()
        }
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        isOpen = false
        closeRequested = false
        catalogIsComplete = false
        openReadiness.didClose()
        openFailure = nil
        catalogReadiness = DeviceCatalogReadiness()
        filesByID.removeAll()
    }

    public func didRemove(_ device: ICDevice) {
        Self.logger.notice("device removed")
        isConnected = false
        isOpen = false
        closeRequested = true
        catalogIsComplete = false
        openReadiness.abandon()
        openFailure = ConnectedDeviceSessionError.sessionClosed
        downloadContinuation?.resume(throwing: ConnectedDeviceSessionError.sessionClosed)
        downloadContinuation = nil
        pendingDownloadDirectory = nil
        pendingDownloadFilename = nil
    }

    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) { _ = refreshCatalog() }
    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) { _ = refreshCatalog() }
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) { _ = refreshCatalog() }
    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        Self.logger.info("complete catalog callback received")
        catalogReadiness.receivedCompleteCatalog()
        _ = refreshCatalog()
    }
    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        Self.logger.info("access restriction removed callback received")
        // `openAndCatalog` observes the authoritative restriction property.
        // No continuation is used, so an early or missing callback cannot hang.
    }
    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

extension ConnectedDeviceSessionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .alreadyOpen: return "The device session is already open."
        case .sessionNotOpen: return "The device session is not open. Scan the device again."
        case .sessionClosed: return "The device disconnected or closed its session."
        case .accessRestricted:
            return "macOS still cannot access this device's media. Keep it connected and unlocked, approve Trust or Allow if prompted, close Photos or Image Capture, then reconnect and try again."
        case .sessionOpenTimedOut:
            return "The device did not finish opening within 2 minutes. Keep it connected and unlocked, approve Trust or Allow if prompted, close Photos or Image Capture, then reconnect and try again."
        case .catalogUnavailable: return "The device media catalog is not available yet."
        case .catalogTimedOut(let percent):
            return "The device media catalog did not become ready within 10 minutes (last progress: \(percent)%). Keep the device unlocked, confirm Trust, reconnect it, and try again."
        case .itemNotFound: return "A selected item is no longer available on the device."
        case .downloadAlreadyInProgress: return "Another device download is already running."
        case .downloadedFileMissing: return "The device reported a download, but the output file is missing."
        case .deleteNotSupported: return "This device does not support deleting imported items. Use Copy instead."
        case .deviceLocked: return "Unlock the device before deleting source items."
        case .deleteFailed: return "The copy is safe, but one or more source items could not be deleted."
        }
    }
}

extension ConnectedDeviceSession: @preconcurrency ICCameraDeviceDownloadDelegate {}
