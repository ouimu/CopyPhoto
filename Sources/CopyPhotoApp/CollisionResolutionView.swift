import SwiftUI
import CopyPhotoCore

/// A name-only collision surfaced by the existing collision analyzer.
///
/// AppModel currently publishes analysis as user-facing strings, so this view
/// deliberately preserves the complete report as the stable identity. The
/// analyzer can later publish structured records without changing the
/// resolution controls below.
struct NameOnlyCollision: Identifiable, Hashable {
    let report: String

    var id: String { report }

    var filename: String {
        report.split(separator: ":", maxSplits: 1).first.map(String.init) ?? report
    }
}

enum CollisionRenameChoice: String, CaseIterable, Identifiable {
    case sequence = "Add sequence number"
    case timestamp = "Add date and time"
    case sourceID = "Add source ID"

    var id: Self { self }

    var example: String {
        switch self {
        case .sequence: return "IMG_0001-001.HEIC"
        case .timestamp: return "IMG_0001-20260713-142530.HEIC"
        case .sourceID: return "IMG_0001-A1B2C3D4.HEIC"
        }
    }
}

struct CollisionResolutionRequest {
    let collisions: [NameOnlyCollision]
    let operation: TransferMode
    let renameStrategy: CollisionRenameChoice
}

/// Displays only collisions whose source and destination names match while
/// their content differs. Actual file mutation is intentionally supplied by
/// the caller so that it remains inside AppModel's journaled transfer flow.
struct CollisionResolutionView: View {
    @ObservedObject var model: AppModel
    var onResolve: (CollisionResolutionRequest) -> Void

    @State private var operation: TransferMode = .copy
    @State private var renameStrategy: CollisionRenameChoice = .sequence
    @State private var selectedReports = Set<String>()

    private var collisions: [NameOnlyCollision] {
        model.collisionAnalysis
            .filter { $0.localizedCaseInsensitiveContains("name collision only") }
            .map(NameOnlyCollision.init(report:))
    }

    private var selectedCollisions: [NameOnlyCollision] {
        collisions.filter { selectedReports.contains($0.report) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Name Collisions").font(.title2.bold())
                Spacer()
                Text("\(collisions.count) found")
                    .foregroundStyle(.secondary)
            }

            Text("Analyze every existing-name collision using file size and SHA-256. Resolution options appear only after analysis completes.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if model.isAnalyzingCollisions {
                analyzingState
            } else if !model.hasCompletedCollisionAnalysis {
                incompleteState
            } else if collisions.isEmpty {
                emptyCompletedState
            } else {
                completedContent
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: collisions) { _, updated in
            selectedReports.formIntersection(Set(updated.map(\.report)))
        }
    }

    private var analyzingState: some View {
        centeredState(
            icon: "arrow.triangle.2.circlepath",
            iconColor: .accentColor,
            title: "Analyzing collisions",
            message: model.collisionAnalysisMessage.isEmpty
                ? "Comparing source items with files in the destination."
                : model.collisionAnalysisMessage,
            showsProgress: true
        ) {
            Button("Cancel Analysis") { model.cancelCollisionAnalysis() }
        }
    }

    private var incompleteState: some View {
        let failed = model.collisionAnalysisMessage.localizedCaseInsensitiveContains("analysis failed")
        let message = model.collisionAnalysisMessage.isEmpty
            ? "Scan the source in Transfer, then analyze all existing-name collisions here."
            : model.collisionAnalysisMessage
        return centeredState(
            icon: failed ? "exclamationmark.triangle" : "magnifyingglass",
            iconColor: failed ? .orange : .secondary,
            title: failed ? "Analysis failed" : "Analysis required",
            message: message
        ) {
            Button(failed ? "Try Again" : "Analyze All Collisions") {
                model.analyzeAllCollisions()
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isRunning || model.isAnalyzingCollisions)
        }
    }

    private var emptyCompletedState: some View {
        centeredState(
            icon: "checkmark.circle",
            iconColor: .green,
            title: "No name-only collisions",
            message: model.collisionAnalysisMessage.isEmpty
                ? "No filename matches with different content were found."
                : model.collisionAnalysisMessage
        ) {
            Button("Analyze Again") { model.analyzeAllCollisions() }
                .disabled(model.isRunning || model.isAnalyzingCollisions)
        }
    }

    private var completedContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(model.collisionAnalysisMessage, systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Analyze Again") { model.analyzeAllCollisions() }
                        .disabled(model.isRunning || model.isAnalyzingCollisions)
                }

                List(collisions, selection: $selectedReports) { collision in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(collision.filename).fontWeight(.medium)
                        Text(collision.report)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .tag(collision.report)
                }
                .frame(height: 240)

                HStack {
                    Button("Select All") {
                        selectedReports = Set(collisions.map(\.report))
                    }
                    Button("Clear") { selectedReports.removeAll() }
                    Spacer()
                    Text("\(selectedCollisions.count) selected")
                        .foregroundStyle(.secondary)
                }

                Form {
                    Picker("Operation", selection: $operation) {
                        Text("Copy and rename; keep source").tag(TransferMode.copy)
                        Text("Move and rename; delete source after verification").tag(TransferMode.move)
                    }
                    Picker("Rename", selection: $renameStrategy) {
                        ForEach(CollisionRenameChoice.allCases) { strategy in
                            Text(strategy.rawValue).tag(strategy)
                        }
                    }
                    LabeledContent("Example", value: renameStrategy.example)
                }
                .formStyle(.grouped)
                .fixedSize(horizontal: false, vertical: true)

                HStack {
                    if operation == .move {
                        Label("Sources are deleted only after the renamed copies are verified.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button(operation == .copy ? "Copy and Rename" : "Move and Rename") {
                        onResolve(CollisionResolutionRequest(
                            collisions: selectedCollisions,
                            operation: operation,
                            renameStrategy: renameStrategy
                        ))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedCollisions.isEmpty || model.isRunning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func centeredState<Actions: View>(
        icon: String,
        iconColor: Color,
        title: String,
        message: String,
        showsProgress: Bool = false,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 42, weight: .regular))
                .foregroundStyle(iconColor)

            VStack(spacing: 7) {
                Text(title)
                    .font(.title2.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
            .frame(maxWidth: 480)

            if showsProgress {
                VStack(spacing: 6) {
                    ProgressView(value: model.progressFraction)
                    HStack {
                        Text(model.currentFilename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(model.currentItem) / \(model.totalItems)")
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 420)
            }

            HStack(spacing: 10) { actions() }
        }
        .frame(maxWidth: .infinity, minHeight: 300, maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
    }
}
