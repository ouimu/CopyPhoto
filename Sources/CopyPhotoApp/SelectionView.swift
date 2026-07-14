import Foundation
import SwiftUI

/// UI-neutral metadata used to present assets from either PhotoKit or
/// ImageCaptureCore without retaining either framework's objects in the view.
struct AssetSelectionItem: Identifiable, Equatable {
    enum MediaKind: String, CaseIterable, Identifiable {
        case photo = "Photos"
        case video = "Videos"

        var id: Self { self }
        var symbol: String { self == .photo ? "photo" : "video" }
    }

    let id: String
    let name: String
    let creationDate: Date?
    let mediaKind: MediaKind
}

enum AssetCatalogPresentationState: Equatable {
    case notLoaded
    case loading
    case loaded
    case empty(String)
    case failed(String)
}

@MainActor
final class AssetSelectionModel: ObservableObject {
    enum Scope: String, CaseIterable, Identifiable {
        case all = "All"
        case filtered = "Date / Type"
        case individual = "Choose Items"

        var id: Self { self }
    }

    @Published var scope: Scope = .all
    @Published var includePhotos = true
    @Published var includeVideos = true
    @Published var usesStartDate = false
    @Published var startDate = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @Published var usesEndDate = false
    @Published var endDate = Date.now
    @Published var selectedIDs = Set<String>()

    func includes(_ item: AssetSelectionItem) -> Bool {
        switch scope {
        case .all:
            return true
        case .individual:
            return selectedIDs.contains(item.id)
        case .filtered:
            let typeIncluded = item.mediaKind == .photo ? includePhotos : includeVideos
            guard typeIncluded else { return false }
            guard let date = item.creationDate else {
                // Undated assets are included when no date boundary is active.
                return !usesStartDate && !usesEndDate
            }
            if usesStartDate && date < startDate { return false }
            if usesEndDate {
                // Treat the selected end day as inclusive.
                let dayAfterEnd = Calendar.current.date(byAdding: .day, value: 1,
                                                         to: Calendar.current.startOfDay(for: endDate)) ?? endDate
                if date >= dayAfterEnd { return false }
            }
            return true
        }
    }

    func selectedItems(from items: [AssetSelectionItem]) -> [AssetSelectionItem] {
        items.filter(includes)
    }

    func selectAll(_ items: [AssetSelectionItem]) {
        selectedIDs.formUnion(items.map(\.id))
    }

    func clearSelection() {
        selectedIDs.removeAll()
    }
}

/// Optional asset selection shown after the source catalog has been scanned.
/// The caller owns the catalog and applies `selection.includes(_:)` before the
/// confirmation dialog and transfer begin.
struct AssetSelectionView: View {
    @ObservedObject var selection: AssetSelectionModel
    let items: [AssetSelectionItem]
    let catalogState: AssetCatalogPresentationState
    let onCatalogRequested: () -> Void
    @State private var searchText = ""

    private var searchedItems: [AssetSelectionItem] {
        guard !searchText.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var resultingCount: Int {
        selection.selectedItems(from: items).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Items", selection: $selection.scope) {
                ForEach(AssetSelectionModel.Scope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.segmented)

            switch selection.scope {
            case .all:
                Text("All accessible photos and videos will be included.")
                    .foregroundStyle(.secondary)
            case .filtered:
                filterControls
            case .individual:
                individualControls
            }

            if !items.isEmpty {
                HStack {
                    Text("\(resultingCount.formatted()) of \(items.count.formatted()) assets selected")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if resultingCount == 0 {
                        Label("Nothing selected", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } else if selection.scope != .individual {
                Text("The catalog will load automatically when the transfer starts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { requestCatalogForIndividualScopeIfNeeded() }
        .onChange(of: selection.scope) { _, _ in requestCatalogForIndividualScopeIfNeeded() }
    }

    private var filterControls: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Media")
                HStack {
                    Toggle("Photos", isOn: $selection.includePhotos)
                    Toggle("Videos", isOn: $selection.includeVideos)
                }
            }
            GridRow {
                Toggle("From", isOn: $selection.usesStartDate)
                DatePicker("", selection: $selection.startDate, displayedComponents: .date)
                    .labelsHidden()
                    .disabled(!selection.usesStartDate)
            }
            GridRow {
                Toggle("Through", isOn: $selection.usesEndDate)
                DatePicker("", selection: $selection.endDate, displayedComponents: .date)
                    .labelsHidden()
                    .disabled(!selection.usesEndDate)
            }
        }
    }

    private var individualControls: some View {
        Group {
            switch catalogState {
            case .notLoaded, .loading:
                catalogMessage(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Loading items…",
                    message: "Reading the available photos and videos from the selected source."
                )
            case .empty(let message):
                catalogMessage(
                    icon: "photo.on.rectangle.angled",
                    title: "No items found",
                    message: message,
                    retryTitle: "Check Again"
                )
            case .failed(let message):
                catalogMessage(
                    icon: "exclamationmark.triangle",
                    title: "Could not load items",
                    message: message,
                    retryTitle: "Try Again"
                )
            case .loaded:
                VStack(spacing: 8) {
                    HStack {
                        TextField("Search filenames", text: $searchText)
                            .textFieldStyle(.roundedBorder)
                        Button("Select Shown") { selection.selectAll(searchedItems) }
                        Button("Clear") { selection.clearSelection() }
                    }

                    List(searchedItems) { item in
                        Toggle(isOn: Binding(
                            get: { selection.selectedIDs.contains(item.id) },
                            set: { selected in
                                if selected { selection.selectedIDs.insert(item.id) }
                                else { selection.selectedIDs.remove(item.id) }
                            }
                        )) {
                            HStack {
                                Image(systemName: item.mediaKind.symbol)
                                    .frame(width: 18)
                                Text(item.name).lineLimit(1)
                                Spacer()
                                if let date = item.creationDate {
                                    Text(date, format: .dateTime.year().month().day())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                    .frame(minHeight: 180, idealHeight: 240)
                }
            }
        }
    }

    private func requestCatalogForIndividualScopeIfNeeded() {
        guard selection.scope == .individual, catalogState == .notLoaded else { return }
        onCatalogRequested()
    }

    private func catalogMessage(
        icon: String,
        title: String,
        message: String,
        retryTitle: String? = nil
    ) -> some View {
        VStack(spacing: 8) {
            if catalogState == .loading || catalogState == .notLoaded {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            Text(title).font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            if let retryTitle {
                Button(retryTitle) { onCatalogRequested() }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 180)
        .padding()
    }
}
