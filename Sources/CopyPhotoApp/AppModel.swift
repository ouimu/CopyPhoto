import AppKit
import Combine
import CryptoKit
import Foundation
import CopyPhotoCore
import CopyPhotoPlatform

private enum CollisionSourceRecord {
    case photo(PhotoLibraryAsset)
    case device(ConnectedDeviceMediaItem)
}

private enum ActiveJobContextError: LocalizedError {
    case destinationChanged

    var errorDescription: String? {
        "The destination selection changed after this job started. Cancel and start a new job to use the new folder."
    }
}

struct FailedTransferReport: Identifiable, Equatable {
    let id = UUID()
    let filename: String
    let byteCount: Int64?
    let creationDate: Date?
    let reason: String
}

@MainActor
final class AppModel: ObservableObject {
    enum SourceChoice: String, CaseIterable, Identifiable {
        case photos = "Photos / iCloud Photos"
        case device = "Connected iPhone / iPad"
        var id: Self { self }
    }

    private struct ActiveJobContext {
        let source: SourceChoice
        let deviceID: String?
        let deviceName: String?
        let mode: TransferMode
        let collision: CollisionPolicy
        let destination: URL
        /// Immutable filter criteria captured before any automatic enumeration.
        let selection: AssetSelection
    }

    @Published var source: SourceChoice = .photos
    @Published var mode: TransferMode = .copy
    @Published var collision: CollisionPolicy = .skip
    @Published var destination: URL?
    @Published var isRunning = false
    @Published var status = "Choose a source and destination."
    @Published var completedCount = 0
    @Published var copiedCount = 0
    @Published var movedCount = 0
    @Published var replacedCount = 0
    @Published var failedCount = 0
    @Published var failedReports: [FailedTransferReport] = []
    @Published var skippedCount = 0
    @Published var currentItem = 0
    @Published var totalItems = 0
    @Published var currentFilename = ""
    @Published var catalogProgressPercent: Int?
    @Published var latestOutputURL: URL?
    @Published var phase = "Idle"
    @Published var isPaused = false
    @Published var devices: [ConnectedDeviceDescriptor] = []
    @Published var selectedDeviceID: String?
    @Published private(set) var activeJobSourceName: String?
    @Published private(set) var activeJobDeviceName: String?
    @Published var collisionAnalysis: [String] = []
    @Published var isAnalyzingCollisions = false
    @Published var hasCompletedCollisionAnalysis = false
    @Published var potentialCollisionCount = 0
    @Published var collisionAnalysisMessage = ""
    @Published var selectionItems: [AssetSelectionItem] = []
    let assetSelection = AssetSelectionModel()

    private let bookmarkStore = DestinationBookmarkStore()
    private let deviceSource = ConnectedDeviceSource()
    private var runningTask: Task<Void, Never>?
    private var scannedSource: SourceChoice?
    private var scannedPhotos: [PhotoLibraryAsset] = []
    private var scannedDeviceItems: [ConnectedDeviceMediaItem] = []
    private var scannedDeviceID: String?
    private var scannedDeviceSession: ConnectedDeviceSession?
    private var collisionSources: [String: CollisionSourceRecord] = [:]
    private var collisionAnalysisTask: Task<Void, Never>?
    private var activeJobContext: ActiveJobContext?
    private var subscriptions: Set<AnyCancellable> = []

    var progressFraction: Double {
        guard totalItems > 0 else { return 0 }
        return min(1, Double(currentItem) / Double(totalItems))
    }

    private func beginJobContext(
        source: SourceChoice,
        deviceID: String?,
        mode: TransferMode,
        collision: CollisionPolicy,
        destination: URL,
        selection: AssetSelection
    ) {
        let deviceName = deviceID.flatMap { id in devices.first(where: { $0.id == id })?.name }
        activeJobContext = ActiveJobContext(
            source: source,
            deviceID: deviceID,
            deviceName: deviceName,
            mode: mode,
            collision: collision,
            destination: destination.standardizedFileURL,
            selection: selection
        )
        activeJobSourceName = source.rawValue
        activeJobDeviceName = source == .device ? (deviceName ?? "Connected iPhone / iPad") : nil
    }

    private func finishActiveJob() {
        isRunning = false
        isPaused = false
        activeJobContext = nil
        activeJobSourceName = nil
        activeJobDeviceName = nil
        runningTask = nil
    }

    private func resetTransferStatusAfterCancellation() {
        phase = "Idle"
        status = "Transfer cancelled. Ready to start again."
        completedCount = 0
        copiedCount = 0
        movedCount = 0
        replacedCount = 0
        failedCount = 0
        failedReports = []
        skippedCount = 0
        currentItem = 0
        totalItems = 0
        currentFilename = ""
        catalogProgressPercent = nil
        latestOutputURL = nil
        isPaused = false
    }

    private func validate(_ resolvedDestination: URL, matches snapshot: URL) throws {
        guard resolvedDestination.standardizedFileURL == snapshot.standardizedFileURL else {
            throw ActiveJobContextError.destinationChanged
        }
    }

    private func hasCurrentCatalog(for source: SourceChoice, deviceID: String?) -> Bool {
        guard scannedSource == source else { return false }
        return source == .photos || scannedDeviceID == deviceID
    }

    private func invalidateScannedCatalog() {
        scannedDeviceSession?.close()
        scannedDeviceSession = nil
        scannedDeviceID = nil
        scannedPhotos = []
        scannedDeviceItems = []
        scannedSource = nil
        selectionItems = []
        assetSelection.clearSelection()
        totalItems = 0
        potentialCollisionCount = 0
        hasCompletedCollisionAnalysis = false
        collisionAnalysis = []
        collisionSources = [:]
    }

    init() {
        deviceSource.devicesDidChange = { [weak self] devices in
            guard let self else { return }
            self.devices = devices
            // Opening an ImageCapture session temporarily removes the device
            // from the browser snapshot on some systems. Never let that
            // transient callback rewrite the identity of an active job.
            if self.isRunning { return }
            if self.selectedDeviceID == nil || !devices.contains(where: { $0.id == self.selectedDeviceID }) {
                self.selectedDeviceID = devices.first?.id
            }
        }
        assetSelection.$scope
            .dropFirst()
            .filter { $0 == .individual }
            .sink { [weak self] _ in self?.loadCatalogForItemSelection() }
            .store(in: &subscriptions)
        $source
            .dropFirst()
            .sink { [weak self] newSource in
                guard let self, !self.isRunning else { return }
                if self.scannedSource != newSource { self.invalidateScannedCatalog() }
                if self.assetSelection.scope == .individual { self.loadCatalogForItemSelection() }
            }
            .store(in: &subscriptions)
        $selectedDeviceID
            .dropFirst()
            .sink { [weak self] newDeviceID in
                guard let self,
                      !self.isRunning,
                      self.source == .device,
                      self.scannedDeviceID != newDeviceID else { return }
                self.invalidateScannedCatalog()
                if self.assetSelection.scope == .individual { self.loadCatalogForItemSelection() }
            }
            .store(in: &subscriptions)
        do { try deviceSource.start() }
        catch { status = "Device discovery could not start: \(error.localizedDescription)" }
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "Choose destination folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try bookmarkStore.save(url)
                destination = url
                hasCompletedCollisionAnalysis = false
                collisionAnalysis = []
                collisionSources = [:]
                refreshPotentialCollisionCount()
                status = "Destination selected."
            } catch {
                status = "Could not save destination access: \(error.localizedDescription)"
            }
        }
    }

    func start() {
        guard let destination else {
            status = "Choose a destination folder first."
            return
        }
        beginJobContext(
            source: source,
            deviceID: selectedDeviceID,
            mode: mode,
            collision: collision,
            destination: destination,
            selection: snapshotSelection()
        )
        isRunning = true
        isPaused = false
        completedCount = 0
        copiedCount = 0
        movedCount = 0
        replacedCount = 0
        failedCount = 0
        failedReports = []
        skippedCount = 0
        currentItem = 0
        catalogProgressPercent = nil
        latestOutputURL = nil
        totalItems = 0
        phase = "Preparing"
        runningTask = Task { await prepareAndRun() }
    }

    private func prepareAndRun() async {
        defer { finishActiveJob() }
        guard let context = activeJobContext else { return }
        if !hasCurrentCatalog(for: context.source, deviceID: context.deviceID) {
            // Enumeration is mandatory internally but never requires a manual
            // Scan action. Preserve the immutable filter captured at Start.
            switch context.source {
            case .photos: await scanPhotos()
            case .device: await scanDevice(deviceID: context.deviceID)
            }
        }
        guard !Task.isCancelled,
              hasCurrentCatalog(for: context.source, deviceID: context.deviceID) else { return }
        switch context.source {
        case .photos: await runPhotosJob()
        case .device: await runDeviceJob()
        }
    }

    func scan() {
        guard !isRunning else { return }
        let requestedSource = source
        let requestedDeviceID = selectedDeviceID
        isRunning = true
        catalogProgressPercent = nil
        phase = "Scanning"
        currentItem = 0
        totalItems = 0
        selectionItems = []
        hasCompletedCollisionAnalysis = false
        collisionAnalysis = []
        collisionSources = [:]
        scannedPhotos = []
        scannedDeviceItems = []
        scannedDeviceID = nil
        scannedDeviceSession?.close()
        scannedDeviceSession = nil
        scannedSource = nil
        runningTask = Task {
            switch requestedSource {
            case .photos: await scanPhotos()
            case .device: await scanDevice(deviceID: requestedDeviceID)
            }
            let requestIsCurrent = source == requestedSource
                && (requestedSource != .device || selectedDeviceID == requestedDeviceID)
            if !requestIsCurrent {
                scannedDeviceSession?.close()
                scannedDeviceSession = nil
                scannedPhotos = []
                scannedDeviceItems = []
                scannedDeviceID = nil
                selectionItems = []
                scannedSource = nil
                status = "The source changed while loading. Loading the current source next."
            }
            isRunning = false
            runningTask = nil
            if !requestIsCurrent, assetSelection.scope == .individual {
                loadCatalogForItemSelection()
            }
        }
    }

    /// Automatically loads the source catalog when individual selection needs
    /// rows. Repeated scope/source events collapse into the one active load.
    func loadCatalogForItemSelection() {
        guard assetSelection.scope == .individual, !isRunning else { return }
        guard !hasCurrentCatalog(for: source, deviceID: selectedDeviceID) else { return }
        scan()
    }

    func cancel() {
        guard isRunning else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you want to cancel?"
        alert.informativeText = "The current operation will stop at the next safe point. Any unverified source items will be retained."
        alert.addButton(withTitle: "Cancel Transfer")
        alert.addButton(withTitle: "Keep Going")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        phase = "Cancelling"
        status = "Cancelling transfer…"
        runningTask?.cancel()
    }

    func togglePause() {
        guard isRunning else { return }
        isPaused.toggle()
        if isPaused {
            status = "Pause requested. The current file will finish safely before pausing."
        } else {
            phase = "Resuming"
            status = "Resuming transfer…"
        }
    }

    func analyzeAllCollisions() {
        guard destination != nil else {
            collisionAnalysisMessage = "Choose a destination folder in Transfer first."
            return
        }
        guard !isRunning, !isAnalyzingCollisions else { return }
        isAnalyzingCollisions = true
        hasCompletedCollisionAnalysis = false
        collisionAnalysisMessage = "Preparing collision analysis…"
        collisionAnalysis = []
        collisionSources = [:]
        currentItem = 0
        totalItems = 0
        phase = "Analyzing collisions"
        collisionAnalysisTask = Task {
            defer { isAnalyzingCollisions = false }
            do {
                if scannedSource != source || selectionItems.isEmpty {
                    collisionAnalysisMessage = "Scanning the selected source…"
                    switch source {
                    case .photos: await scanPhotos()
                    case .device: await scanDevice()
                    }
                }
                guard scannedSource == source, !selectionItems.isEmpty else {
                    throw CocoaError(.fileReadNoPermission)
                }
                collisionAnalysisMessage = "Comparing all existing filenames…"
                try await bookmarkStore.withResolvedDestination { destination in
                    switch source {
                    case .photos: try await analyzePhotoCollisions(in: destination)
                    case .device: try await analyzeDeviceCollisions(in: destination)
                    }
                }
                hasCompletedCollisionAnalysis = true
                phase = "Analysis finished"
                status = "Collision analysis finished: \(collisionAnalysis.count) filename collisions checked."
                let nameOnly = collisionAnalysis.filter { $0.localizedCaseInsensitiveContains("name collision only") }.count
                collisionAnalysisMessage = "Analysis complete: \(nameOnly) name-only collisions need handling."
            } catch is CancellationError {
                phase = "Analysis cancelled"
                status = "Collision analysis cancelled. No resolution action was taken."
                collisionAnalysisMessage = status
            } catch {
                collisionAnalysis = ["Analysis failed: \(error.localizedDescription)"]
                collisionAnalysisMessage = collisionAnalysis[0]
            }
        }
    }

    func cancelCollisionAnalysis() {
        collisionAnalysisTask?.cancel()
    }

    func resolveNameOnlyCollisions(_ request: CollisionResolutionRequest) {
        guard !request.collisions.isEmpty, !isRunning else { return }
        if request.operation == .move {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Move and rename \(request.collisions.count) collision items?"
            alert.informativeText = "Each source is deleted only after its uniquely renamed destination file is fully written and verified."
            alert.addButton(withTitle: "Move and Rename")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        guard let destination else { return }
        beginJobContext(
            source: source,
            deviceID: selectedDeviceID,
            mode: request.operation,
            collision: .skip,
            destination: destination,
            selection: .allAccessible
        )
        isRunning = true
        isPaused = false
        completedCount = 0
        copiedCount = 0
        movedCount = 0
        replacedCount = 0
        failedCount = 0
        failedReports = []
        skippedCount = 0
        currentItem = 0
        latestOutputURL = nil
        totalItems = request.collisions.count
        runningTask = Task { await performCollisionResolution(request) }
    }

    private func runPhotosJob() async {
        guard let context = activeJobContext else { return }
        let sourceAdapter = PhotoLibrarySource()
        let assets = scannedPhotos.filter {
            context.selection.includes(scannedCandidate(for: $0))
        }
        totalItems = assets.count
        guard !assets.isEmpty else {
            phase = "No matching items"
            status = "No Photos items match the current selection. Change the filters and try again."
            return
        }

        let alert = NSAlert()
        alert.alertStyle = context.mode == .move ? .critical : .informational
        alert.messageText = context.mode == .move
            ? "Move \(assets.count) selected Photos items?"
            : "Copy \(assets.count) selected Photos items?"
        alert.informativeText = context.mode == .move
            ? "The items matching your selection will be exported first. Only fully exported items are then deleted from Photos. With iCloud Photos, deletion syncs to iCloud and your other devices. Items normally remain in Recently Deleted."
            : "The \(assets.count) items matching your selection will be copied to the destination. Sources will be kept."
        alert.addButton(withTitle: context.mode == .move ? "Export, Verify & Delete" : "Copy Selected")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            phase = "Cancelled"
            status = "Transfer cancelled before it started."
            return
        }

        do {
            try await bookmarkStore.withResolvedDestination { destination in
                try self.validate(destination, matches: context.destination)
                let support = try FileManager.default.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                ).appendingPathComponent("CopyPhoto", isDirectory: true)
                let journal = try TransferJournal(fileURL: support.appendingPathComponent("journal.json"))
                let coordinator = PhotoTransferCoordinator(source: sourceAdapter, journal: journal)
                self.status = "Transferring \(assets.count) assets…"
                for (index, asset) in assets.enumerated() {
                    try Task.checkCancellation()
                    try await waitWhilePaused()
                    self.currentFilename = asset.resources.first?.originalFilename ?? asset.id
                    self.phase = context.mode == .move ? "Copying, verifying & moving" : "Copying & verifying"
                    self.status = "Processing \(index + 1) of \(assets.count): \(self.currentFilename)"
                    do {
                        let result = try await coordinator.transfer(
                            asset: asset, to: destination, policy: context.collision, mode: context.mode
                        )
                        self.record(
                            result,
                            filename: self.currentFilename,
                            byteCount: nil,
                            creationDate: asset.creationDate
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        self.recordFailure(
                            filename: self.currentFilename,
                            byteCount: nil,
                            creationDate: asset.creationDate,
                            reason: error.localizedDescription
                        )
                        self.status = "Failed \(index + 1) of \(assets.count) (\(self.currentFilename)): \(error.localizedDescription)"
                    }
                    self.currentItem = index + 1
                }
                self.phase = "Finished"
                self.status = completionStatus()
            }
        } catch is CancellationError {
            resetTransferStatusAfterCancellation()
        } catch {
            failedCount += 1
            status = "Transfer stopped: \(error.localizedDescription)"
        }
    }

    private func runDeviceJob() async {
        guard let context = activeJobContext, let deviceID = context.deviceID else {
            phase = "Waiting for device"
            status = "No iPhone or iPad was found. Connect, unlock, and trust this Mac, then try again."
            return
        }

        do {
            guard let session = scannedDeviceSession else {
                status = "Scan the connected device again before starting."
                return
            }
            let items = scannedDeviceItems.filter {
                context.selection.includes(scannedCandidate(for: $0))
            }
            totalItems = items.count
            guard !items.isEmpty else {
                phase = "No matching items"
                status = "No device photos or videos match the current selection. Change the filters and try again."
                return
            }

            if context.mode == .move {
                guard session.canDeleteVerifiedItems else {
                    phase = "Move unavailable"
                    status = "This device is locked, restricted, or does not support deletion. Choose Copy or unlock/trust the device."
                    return
                }
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Move \(items.count) selected items from this device?"
                alert.informativeText = "Each selected item is downloaded and verified before its source is deleted."
                alert.addButton(withTitle: "Copy, Verify & Delete")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else {
                    phase = "Cancelled"
                    status = "Move cancelled before transfer."
                    return
                }
            } else {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "Copy \(items.count) selected items from this device?"
                alert.informativeText = "The \(items.count) photos and videos matching your selection will be copied. Sources will be kept."
                alert.addButton(withTitle: "Copy Selected")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else {
                    phase = "Cancelled"
                    status = "Transfer cancelled before it started."
                    return
                }
            }

            // Keep the complete scanned session/catalog when confirmation is
            // cancelled or Move is unavailable. A retry reuses it instead of
            // creating an overlapping ImageCapture wrapper/open request.
            defer {
                session.close()
                scannedDeviceSession = nil
                scannedSource = nil
                scannedDeviceID = nil
            }

            try await bookmarkStore.withResolvedDestination { destination in
                try self.validate(destination, matches: context.destination)
                let support = try FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: true
                ).appendingPathComponent("CopyPhoto", isDirectory: true)
                let journal = try TransferJournal(fileURL: support.appendingPathComponent("journal.json"))
                let coordinator = ConnectedDeviceTransferCoordinator(deleter: session, journal: journal)
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    try await waitWhilePaused()
                    self.currentFilename = item.name
                    self.phase = context.mode == .move ? "Downloading, verifying & deleting" : "Downloading & verifying"
                    self.status = "Processing \(index + 1) of \(items.count): \(item.name)"
                    do {
                        let asset = session.transferAsset(for: item, deviceIdentifier: deviceID)
                        let result = try await coordinator.transfer(
                            asset: asset, to: destination, policy: context.collision, mode: context.mode
                        )
                        self.record(
                            result,
                            filename: item.name,
                            byteCount: item.byteCount >= 0 ? item.byteCount : nil,
                            creationDate: item.creationDate
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        self.recordFailure(
                            filename: item.name,
                            byteCount: item.byteCount >= 0 ? item.byteCount : nil,
                            creationDate: item.creationDate,
                            reason: error.localizedDescription
                        )
                        self.status = "Failed \(index + 1) of \(items.count) (\(item.name)): \(error.localizedDescription)"
                    }
                    self.currentItem = index + 1
                }
            }
            phase = "Finished"
            status = completionStatus()
        } catch is CancellationError {
            resetTransferStatusAfterCancellation()
        } catch {
            failedCount += 1
            phase = "Failed"
            status = "Connected-device transfer stopped: \(error.localizedDescription)"
        }
    }

    private func scanPhotos() async {
        let sourceAdapter = PhotoLibrarySource()
        status = "Requesting Photos access…"
        let authorization = await sourceAdapter.requestReadWriteAuthorization()
        guard authorization == .authorized || authorization == .limited else {
            phase = "Permission required"
            status = "Photos access was not granted. Allow read-write access in System Settings."
            return
        }
        status = "Scanning accessible photos and videos…"
        let assets = await sourceAdapter.fetchAssets()
        scannedPhotos = assets
        scannedDeviceID = nil
        selectionItems = assets.map(selectionItem(for:))
        scannedSource = .photos
        totalItems = assets.count
        phase = "Ready"
        status = "Found \(assets.count) accessible Photos assets. Choose a scope, then press Start."
        refreshPotentialCollisionCount()
    }

    private func scanDevice(deviceID requestedDeviceID: String? = nil) async {
        guard let deviceID = requestedDeviceID ?? selectedDeviceID else {
            phase = "Waiting for device"
            status = "No iPhone or iPad was found. Connect, unlock, and trust this Mac."
            return
        }
        do {
            status = "Preparing connected-device access… Keep the device unlocked and approve Trust if prompted."
            let session = try deviceSource.session(forDeviceID: deviceID)
            let items = try await session.openAndCatalog { [weak self] reportedPercent, mediaFileCount in
                guard let self else { return }
                let percent = min(100, max(0, reportedPercent))
                self.catalogProgressPercent = reportedPercent >= 0 ? percent : nil
                self.phase = "Loading device catalog"
                self.currentItem = percent
                self.totalItems = 100
                self.status = reportedPercent >= 0
                    ? "Loading the connected-device catalog… \(percent)% (\(mediaFileCount) items found)"
                    : "Preparing the connected-device catalog… \(mediaFileCount) items found"
            }
            catalogProgressPercent = nil
            scannedDeviceSession = session
            scannedDeviceID = deviceID
            scannedDeviceItems = items
            selectionItems = items.map(selectionItem(for:))
            scannedSource = .device
            totalItems = items.count
            phase = "Ready"
            status = "Found \(items.count) importable device items. Choose a scope, then press Start."
            refreshPotentialCollisionCount()
        } catch is CancellationError {
            resetTransferStatusAfterCancellation()
        } catch {
            catalogProgressPercent = nil
            currentItem = 0
            totalItems = 0
            currentFilename = ""
            phase = "Scan failed"
            status = "Could not scan the connected device: \(error.localizedDescription)"
        }
    }

    private func selectionItem(for asset: PhotoLibraryAsset) -> AssetSelectionItem {
        AssetSelectionItem(
            id: asset.id,
            name: asset.resources.first?.originalFilename ?? asset.id,
            creationDate: asset.creationDate,
            mediaKind: asset.mediaKind == .video ? .video : .photo
        )
    }

    private func selectionItem(for item: ConnectedDeviceMediaItem) -> AssetSelectionItem {
        AssetSelectionItem(
            id: item.id,
            name: item.name,
            creationDate: item.creationDate,
            mediaKind: item.mediaKind == .video ? .video : .photo
        )
    }

    private func scannedCandidate(for asset: PhotoLibraryAsset) -> ScannedAssetCandidate {
        ScannedAssetCandidate(
            id: asset.id,
            filename: asset.resources.first?.originalFilename ?? asset.id,
            mediaKind: asset.mediaKind == .video ? .video : .photo,
            creationDate: asset.creationDate
        )
    }

    private func scannedCandidate(for item: ConnectedDeviceMediaItem) -> ScannedAssetCandidate {
        ScannedAssetCandidate(
            id: item.id,
            filename: item.name,
            mediaKind: item.mediaKind == .video ? .video : .photo,
            creationDate: item.creationDate
        )
    }

    /// Captures filter controls before automatic enumeration so a scan cannot
    /// silently broaden a Date/Type or individual request into All assets.
    private func snapshotSelection() -> AssetSelection {
        switch assetSelection.scope {
        case .all:
            return .allAccessible
        case .individual:
            let ids = scannedSource == source ? assetSelection.selectedIDs : []
            return AssetSelection(selectedAssetIDs: ids)
        case .filtered:
            let mediaFilter: AssetMediaFilter
            switch (assetSelection.includePhotos, assetSelection.includeVideos) {
            case (true, true): mediaFilter = .all
            case (true, false): mediaFilter = .photos
            case (false, true): mediaFilter = .videos
            case (false, false): mediaFilter = .none
            }

            let dateRange: ClosedRange<Date>?
            if assetSelection.usesStartDate || assetSelection.usesEndDate {
                let lower = assetSelection.usesStartDate ? assetSelection.startDate : .distantPast
                let upper: Date
                if assetSelection.usesEndDate {
                    let startOfEndDay = Calendar.current.startOfDay(for: assetSelection.endDate)
                    upper = (Calendar.current.date(byAdding: .day, value: 1, to: startOfEndDay)
                        ?? assetSelection.endDate).addingTimeInterval(-0.001)
                } else {
                    upper = .distantFuture
                }
                if upper < lower {
                    return AssetSelection(mediaFilter: mediaFilter, selectedAssetIDs: [])
                }
                dateRange = lower...upper
            } else {
                dateRange = nil
            }
            return AssetSelection(mediaFilter: mediaFilter, dateRange: dateRange)
        }
    }

    private func waitWhilePaused() async throws {
        while isPaused {
            phase = "Paused"
            status = "Paused after completing the previous file."
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func refreshPotentialCollisionCount() {
        guard let destination else {
            potentialCollisionCount = 0
            return
        }
        switch scannedSource {
        case .photos:
            potentialCollisionCount = scannedPhotos.filter { asset in
                guard let name = asset.resources.first?.originalFilename else { return false }
                return FileManager.default.fileExists(atPath: destination.appendingPathComponent(name).path)
            }.count
        case .device:
            potentialCollisionCount = scannedDeviceItems.filter {
                FileManager.default.fileExists(atPath: destination.appendingPathComponent($0.name).path)
            }.count
        case nil:
            potentialCollisionCount = 0
        }
    }

    private func analyzePhotoCollisions(in destination: URL) async throws {
        let candidates = scannedPhotos.compactMap { asset -> (PhotoLibraryAsset, String, PhotoLibraryResource, URL)? in
            guard let resource = asset.resources.first else { return nil }
            let output = destination.appendingPathComponent(resource.originalFilename)
            return FileManager.default.fileExists(atPath: output.path)
                ? (asset, resource.originalFilename, resource, output) : nil
        }
        guard !candidates.isEmpty else {
            collisionAnalysis = ["No skipped-name collision was found in the scanned photo sample."]
            return
        }
        totalItems = candidates.count
        var reports: [String] = []
        for (index, candidate) in candidates.enumerated() {
            let (asset, name, resource, existing) = candidate
            try Task.checkCancellation()
            currentFilename = name
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("copyphoto-check-\(UUID().uuidString).\(existing.pathExtension)")
            try await resource.write(to: temporary)
            let same = try Self.compareAndRemoveTemporary(temporary, existing: existing)
            let report = "\(name): \(same ? "same content (SHA-256 match)" : "name collision only (content differs)")"
            reports.append(report)
            if !same { collisionSources[report] = .photo(asset) }
            currentItem = index + 1
        }
        collisionAnalysis = reports
    }

    private func analyzeDeviceCollisions(in destination: URL) async throws {
        guard let session = scannedDeviceSession else {
            collisionAnalysis = ["Scan the connected device again before analysis."]
            return
        }
        let candidates = scannedDeviceItems.filter {
            FileManager.default.fileExists(atPath: destination.appendingPathComponent($0.name).path)
        }
        guard !candidates.isEmpty else {
            collisionAnalysis = ["No skipped-name collision was found in the scanned device sample."]
            return
        }
        totalItems = candidates.count
        var reports: [String] = []
        for (index, item) in candidates.enumerated() {
            try Task.checkCancellation()
            currentFilename = item.name
            let existing = destination.appendingPathComponent(item.name)
            let existingSize = try existing.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            if let existingSize, existingSize != item.byteCount {
                let report = "\(item.name): name collision only (source \(item.byteCount) bytes, destination \(existingSize) bytes)"
                reports.append(report)
                collisionSources[report] = .device(item)
                currentItem = index + 1
                continue
            }
            let temporaryName = "copyphoto-check-\(UUID().uuidString).\(existing.pathExtension)"
            let temporary = try await session.download(
                itemID: item.id,
                to: FileManager.default.temporaryDirectory,
                filename: temporaryName
            )
            let same = try Self.compareAndRemoveTemporary(temporary, existing: existing)
            let report = "\(item.name): \(same ? "same content (SHA-256 match)" : "name collision only (SHA-256 differs)")"
            reports.append(report)
            if !same { collisionSources[report] = .device(item) }
            currentItem = index + 1
        }
        collisionAnalysis = reports
    }

    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func compareAndRemoveTemporary(_ temporary: URL, existing: URL) throws -> Bool {
        defer { try? FileManager.default.removeItem(at: temporary) }
        return try sha256(temporary) == sha256(existing)
    }

    private func performCollisionResolution(_ request: CollisionResolutionRequest) async {
        defer { finishActiveJob() }
        guard let context = activeJobContext else { return }
        do {
            try await bookmarkStore.withResolvedDestination { destination in
                try self.validate(destination, matches: context.destination)
                let support = try FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: true
                ).appendingPathComponent("CopyPhoto", isDirectory: true)
                let journal = try TransferJournal(fileURL: support.appendingPathComponent("journal.json"))

                for (index, collision) in request.collisions.enumerated() {
                    try Task.checkCancellation()
                    try await waitWhilePaused()
                    guard let record = collisionSources[collision.report] else { continue }
                    currentFilename = collision.filename
                    phase = "Renaming collision"
                    status = "Resolving \(index + 1) of \(request.collisions.count): \(collision.filename)"

                    switch record {
                    case .photo(let asset):
                        let coordinator = PhotoTransferCoordinator(journal: journal)
                        let result = try await coordinator.transfer(
                            asset: asset,
                            to: destination,
                            policy: .skip,
                            mode: context.mode,
                            renameStrategy: coreRenameStrategy(request.renameStrategy, sourceID: asset.id)
                        )
                        self.record(
                            result,
                            filename: collision.filename,
                            byteCount: nil,
                            creationDate: asset.creationDate
                        )
                    case .device(let item):
                        guard let session = scannedDeviceSession, let deviceID = context.deviceID else {
                            throw ConnectedDeviceSessionError.sessionNotOpen
                        }
                        let coordinator = ConnectedDeviceTransferCoordinator(deleter: session, journal: journal)
                        let result = try await coordinator.transfer(
                            asset: session.transferAsset(for: item, deviceIdentifier: deviceID),
                            to: destination,
                            policy: .skip,
                            mode: context.mode,
                            renameStrategy: coreRenameStrategy(request.renameStrategy, sourceID: item.id)
                        )
                        self.record(
                            result,
                            filename: collision.filename,
                            byteCount: item.byteCount >= 0 ? item.byteCount : nil,
                            creationDate: item.creationDate
                        )
                    }
                    currentItem = index + 1
                }
            }
            let resolved = Set(request.collisions.map(\.report))
            collisionAnalysis.removeAll { resolved.contains($0) }
            for report in resolved { collisionSources.removeValue(forKey: report) }
            phase = "Finished"
            status = completionStatus()
        } catch is CancellationError {
            resetTransferStatusAfterCancellation()
        } catch {
            phase = "Failed"
            if !currentFilename.isEmpty {
                recordFailure(
                    filename: currentFilename,
                    byteCount: nil,
                    creationDate: nil,
                    reason: error.localizedDescription
                )
            }
            status = "Collision resolution stopped: \(error.localizedDescription)"
        }
    }

    private func coreRenameStrategy(
        _ choice: CollisionRenameChoice,
        sourceID: String
    ) -> CopyPhotoCore.CollisionRenameStrategy {
        switch choice {
        case .sequence: return .sequence
        case .timestamp: return .timestamp(Date())
        case .sourceID: return .sourceIdentifier(sourceID)
        }
    }

    private func record(
        _ result: PhotoAssetTransferResult,
        filename: String,
        byteCount: Int64?,
        creationDate: Date?
    ) {
        switch result.disposition {
        case .skipped:
            skippedCount += 1
            status = "Skipped \(filename): a destination filename already exists; no source was deleted."
        case .transferred:
            recordVerifiedTransfer(
                outcomes: result.resourceOutcomes,
                destinations: result.verifiedDestinations,
                deletionSucceeded: result.deletion == .deleted,
                deletionFailureReason: {
                    if case .failed(let message) = result.deletion { return message }
                    return nil
                }(),
                filename: filename,
                byteCount: byteCount,
                creationDate: creationDate
            )
        }
    }

    private func record(
        _ result: ConnectedDeviceTransferResult,
        filename: String,
        byteCount: Int64?,
        creationDate: Date?
    ) {
        switch result.disposition {
        case .skipped:
            skippedCount += 1
            status = "Skipped \(filename): a destination filename already exists; no source was deleted."
        case .transferred:
            recordVerifiedTransfer(
                outcomes: result.resourceOutcomes,
                destinations: result.verifiedDestinations,
                deletionSucceeded: result.deletion == .deleted,
                deletionFailureReason: {
                    if case .failed(let message) = result.deletion { return message }
                    return nil
                }(),
                filename: filename,
                byteCount: byteCount,
                creationDate: creationDate
            )
        }
    }

    private func recordFailure(
        filename: String,
        byteCount: Int64?,
        creationDate: Date?,
        reason: String
    ) {
        failedCount += 1
        failedReports.append(
            FailedTransferReport(
                filename: filename,
                byteCount: byteCount,
                creationDate: creationDate,
                reason: reason
            )
        )
    }

    /// Counts success only after the coordinator returns its verified publish
    /// receipt. A Move deletion failure is reported as copied-but-retained,
    /// never as a successful move.
    private func recordVerifiedTransfer(
        outcomes: [TransferOutcome],
        destinations: [URL],
        deletionSucceeded: Bool,
        deletionFailureReason: String?,
        filename: String,
        byteCount: Int64?,
        creationDate: Date?
    ) {
        guard !outcomes.isEmpty, outcomes.count == destinations.count else {
            recordFailure(
                filename: filename,
                byteCount: byteCount,
                creationDate: creationDate,
                reason: "The transfer did not return a complete verified destination receipt."
            )
            status = "Failed \(filename): the transfer did not return a complete verified destination receipt."
            return
        }
        latestOutputURL = destinations.last
        let path = destinations.last?.path ?? filename
        completedCount += 1
        if deletionSucceeded {
            movedCount += 1
            status = "Moved and verified: \(path)"
        } else {
            copiedCount += 1
            if outcomes.contains(.replaced) {
                replacedCount += 1
                status = "Replaced and verified (no new file created): \(path)"
            } else {
                status = "Copied and verified: \(path)"
            }
            if let deletionFailureReason {
                recordFailure(
                    filename: filename,
                    byteCount: byteCount,
                    creationDate: creationDate,
                    reason: deletionFailureReason
                )
                status = "Copied and verified at \(path), but source deletion failed; the source was retained."
            }
        }
    }

    private func completionStatus() -> String {
        "Finished: \(copiedCount) copied (\(replacedCount) replaced), \(movedCount) moved, \(skippedCount) skipped, \(failedCount) failed."
    }
}
