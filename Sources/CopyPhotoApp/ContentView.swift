import AppKit
import SwiftUI
import CopyPhotoCore

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            transferView
                .tabItem { Label("Transfer", systemImage: "arrow.right.doc.on.clipboard") }
            if model.potentialCollisionCount > 0 || model.isAnalyzingCollisions || model.hasCompletedCollisionAnalysis {
                CollisionResolutionView(model: model) { model.resolveNameOnlyCollisions($0) }
                    .tabItem { Label("Collisions (\(model.potentialCollisionCount))", systemImage: "rectangle.on.rectangle.badge.plus") }
            }
            if !model.failedReports.isEmpty {
                failedReportView
                    .tabItem { Label("Failed (\(model.failedReports.count))", systemImage: "exclamationmark.triangle") }
            }
        }
    }

    private var transferView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("CopyPhoto").font(.largeTitle.bold())
                Text("Export original photos and videos from Photos or a connected Apple device.")
                    .foregroundStyle(.secondary)

                Form {
                    Picker("Source", selection: $model.source) {
                        ForEach(AppModel.SourceChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.source == .device {
                        if model.isRunning {
                            LabeledContent("Device", value: model.activeJobDeviceName ?? "Connected device")
                        } else {
                            Picker("Device", selection: $model.selectedDeviceID) {
                                Text("No device selected").tag(String?.none)
                                ForEach(model.devices) { device in
                                    Text(device.name).tag(Optional(device.id))
                                }
                            }
                        }
                    }
                    Picker("Operation", selection: $model.mode) {
                        Text("Copy — keep source").tag(TransferMode.copy)
                        Text("Move — delete source after verification").tag(TransferMode.move)
                    }
                    Picker("Existing file", selection: $model.collision) {
                        Text("Skip and keep source").tag(CollisionPolicy.skip)
                        Text("Replace safely").tag(CollisionPolicy.replace)
                    }
                    LabeledContent("Destination") {
                        HStack {
                            Text(model.destination?.path ?? "Not selected")
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .help(model.destination?.path ?? "Choose a destination folder before starting.")
                            Button("Choose…") { model.chooseDestination() }
                        }
                    }
                }
                .formStyle(.grouped)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(model.isRunning || model.isAnalyzingCollisions)

                AssetSelectionView(
                    selection: model.assetSelection,
                    items: model.selectionItems,
                    catalogState: catalogPresentationState,
                    onCatalogRequested: requestItemCatalog
                )
                .disabled(model.isRunning || model.isAnalyzingCollisions)

                if model.isRunning || model.totalItems > 0 || model.latestOutputURL != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: model.progressFraction)
                        HStack {
                            Text("\(model.phase): \(model.currentItem) / \(model.totalItems)")
                            Spacer()
                            Text(model.currentFilename).lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text("Copied \(model.copiedCount) (replaced \(model.replacedCount))  •  Moved \(model.movedCount)  •  Skipped \(model.skippedCount)  •  Failed \(model.failedCount)")
                            .font(.caption.monospacedDigit())
                        if let output = model.latestOutputURL {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("Last output")
                                    .font(.caption.weight(.semibold))
                                Text(output.path)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                    .help(output.path)
                                Spacer()
                                Button("Show in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([output])
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                Text(model.status).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    if model.isRunning {
                        if canPauseCurrentJob {
                            Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }
                        }
                        Button("Cancel") { model.cancel() }
                    }
                    Button("Start") { model.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.destination == nil || model.isRunning || model.isAnalyzingCollisions)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    private var catalogPresentationState: AssetCatalogPresentationState {
        if !model.selectionItems.isEmpty { return .loaded }
        guard model.assetSelection.scope == .individual else { return .notLoaded }
        if model.isRunning { return .loading }
        if model.phase == "Ready" || model.phase == "No media" {
            return .empty(model.status)
        }
        if model.phase == "Scan failed"
            || model.phase == "Waiting for device"
            || model.phase == "Permission required"
            || model.phase == "Cancelled" {
            return .failed(model.status)
        }
        return .notLoaded
    }

    private var canPauseCurrentJob: Bool {
        switch model.phase {
        case "Preparing", "Scanning", "Loading device catalog", "Cancelling": return false
        default: return true
        }
    }

    private func requestItemCatalog() {
        model.loadCatalogForItemSelection()
    }

    private var failedReportView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Failed Copy Report").font(.title2.bold())
                Spacer()
                Text("\(model.failedReports.count) failed")
                    .foregroundStyle(.secondary)
            }

            Table(model.failedReports) {
                TableColumn("File Name") { report in
                    Text(report.filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(report.filename)
                }
                TableColumn("Size") { report in
                    Text(formattedByteCount(report.byteCount))
                        .monospacedDigit()
                }
                .width(min: 110, ideal: 130)
                TableColumn("Date") { report in
                    Text(formattedDate(report.creationDate))
                        .monospacedDigit()
                }
                .width(min: 150, ideal: 180)
                TableColumn("Reason") { report in
                    Text(report.reason)
                        .lineLimit(3)
                        .help(report.reason)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func formattedByteCount(_ byteCount: Int64?) -> String {
        guard let byteCount else { return "Unknown" }
        return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "Unknown" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
