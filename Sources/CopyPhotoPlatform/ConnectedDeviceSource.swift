import CopyPhotoCore
import Foundation
import ImageCaptureCore

/// A stable, UI-safe description of a camera-class device discovered through
/// ImageCaptureCore. Framework objects intentionally do not cross this boundary.
public struct ConnectedDeviceDescriptor: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Lifecycle errors reported by the connected-device discovery adapter.
public enum ConnectedDeviceSourceError: Error, Equatable, Sendable {
    case alreadyStarted
    case deviceNotFound
    case deviceIsNotCamera
    case sessionBusy
}

/// Discovers iPhone, iPad, and camera-class devices exposed by
/// ImageCaptureCore. Discovery does not imply that a device is unlocked,
/// trusted, ready, or able to delete imported media.
///
/// All entry points and callbacks are main-actor isolated because
/// ImageCaptureCore delegate delivery is run-loop based. Callers receive value
/// snapshots rather than retaining `ICDevice` instances.
@MainActor
public final class ConnectedDeviceSource: NSObject {
    public typealias DevicesDidChange = @MainActor ([ConnectedDeviceDescriptor]) -> Void

    private let browser: ICDeviceBrowser
    private var discoveredDevices: [String: ICDevice] = [:]
    private var sessionsByDeviceID: [String: ConnectedDeviceSession] = [:]
    private var isStarted = false

    /// Called after the current discovery snapshot changes.
    public var devicesDidChange: DevicesDidChange?

    public override convenience init() {
        self.init(browser: ICDeviceBrowser())
    }

    /// Injection point for a configured browser in platform integration tests.
    public init(browser: ICDeviceBrowser) {
        self.browser = browser
        super.init()
        browser.delegate = self
    }

    deinit {
        browser.stop()
    }

    public var devices: [ConnectedDeviceDescriptor] {
        discoveredDevices.values
            .map(Self.describe)
            .sorted {
                let comparison = $0.name.localizedStandardCompare($1.name)
                return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
            }
    }

    public func start() throws {
        guard !isStarted else { throw ConnectedDeviceSourceError.alreadyStarted }

        // ImageCaptureCore uses camera-class devices for phones and tablets
        // that expose importable media. Actual media availability is known
        // only after opening an ICCameraDevice session and cataloguing it.
        browser.browsedDeviceTypeMask = .camera
        isStarted = true
        browser.start()
    }

    public func stop() {
        guard isStarted else { return }
        browser.stop()
        isStarted = false
        discoveredDevices.removeAll()
        sessionsByDeviceID.removeAll()
        publishSnapshot()
    }

    /// Creates a session adapter for a currently discovered camera device.
    /// The returned adapter owns the device delegate while its session is open.
    public func session(forDeviceID id: String) throws -> ConnectedDeviceSession {
        if let existing = sessionsByDeviceID[id] {
            guard existing.canBeReusedBySource else {
                throw ConnectedDeviceSourceError.sessionBusy
            }
            return existing
        }
        guard let device = discoveredDevices[id] else {
            throw ConnectedDeviceSourceError.deviceNotFound
        }
        guard let camera = device as? ICCameraDevice else {
            throw ConnectedDeviceSourceError.deviceIsNotCamera
        }
        let session = ConnectedDeviceSession(device: camera)
        sessionsByDeviceID[id] = session
        return session
    }

    /// Connected-device recovery intentionally remains manual-review-only.
    /// ImageCaptureCore documents `fileSystemPath` only for mass-storage
    /// transport, and the fallback object identity is process-local. Until the
    /// physical iPhone/iPad matrix proves a stable cross-session item identity,
    /// absence must not authorize a second destructive request.
    public func deletionRecoveryReconciliation(
        deviceID: String,
        itemIdentifiers: [String],
        observedAt: Date = Date()
    ) -> TransferJournalSourceReconciliation {
        let isConnected = discoveredDevices[deviceID] != nil
        let detail = isConnected
            ? "Connected-device item identity is not proven stable across sessions; review the source manually"
            : "The original connected device is unavailable; source presence cannot be reconciled"
        return TransferJournalSourceReconciliation(
            sourceIdentity: "imagecapture:\(deviceID)",
            observedAt: observedAt,
            items: StableMediaCatalog.deduplicated(itemIdentifiers, identifier: \.self).map {
                TransferJournalSourcePresenceItem(
                    sourceIdentifier: $0,
                    presence: .unavailable,
                    detail: detail
                )
            }
        )
    }

    private static func describe(_ device: ICDevice) -> ConnectedDeviceDescriptor {
        // Prefer the framework's persistent identity so a reconnect can be
        // reconciled without using a mutable, non-unique display name.
        ConnectedDeviceDescriptor(
            id: device.persistentIDString
                ?? device.uuidString
                ?? "imagecapture:\(ObjectIdentifier(device).hashValue)",
            name: device.name ?? "Connected Device"
        )
    }

    private func publishSnapshot() {
        devicesDidChange?(devices)
    }
}

@MainActor
extension ConnectedDeviceSource: @preconcurrency ICDeviceBrowserDelegate {
    public func deviceBrowser(
        _ browser: ICDeviceBrowser,
        didAdd device: ICDevice,
        moreComing: Bool
    ) {
        let id = Self.describe(device).id
        discoveredDevices[id] = device
        if !moreComing { publishSnapshot() }
    }

    public func deviceBrowser(
        _ browser: ICDeviceBrowser,
        didRemove device: ICDevice,
        moreGoing: Bool
    ) {
        let id = Self.describe(device).id
        discoveredDevices.removeValue(forKey: id)
        sessionsByDeviceID.removeValue(forKey: id)
        if !moreGoing { publishSnapshot() }
    }
}

extension ConnectedDeviceSourceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .alreadyStarted: return "Device discovery is already running."
        case .deviceNotFound: return "The selected device is no longer connected."
        case .deviceIsNotCamera: return "The selected device does not expose importable media."
        case .sessionBusy:
            return "The device is still finishing a previous ImageCapture session. Wait briefly or reconnect it, then try again."
        }
    }
}
