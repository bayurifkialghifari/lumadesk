import AppKit
import MuMoDeskCore
import MuMoDeskEngine
import QuickLook
import SwiftUI

extension MediaItem: @retroactive Identifiable {}

private enum CollectionLayout: String {
    case grid, list
}

/// The animations in the library as a grid or a table, with import, selection, and actions.
struct CollectionView: View {
    @Environment(AppModel.self) private var model
    @State private var previewURL: URL?
    @State private var renaming: MediaItem?
    @State private var newName = ""
    @State private var pendingDelete: Set<String> = []
    @State private var isDropTarget = false
    /// Where a Shift-click range starts in the grid.
    @State private var anchor: String?

    private var title: String {
        switch model.sidebar ?? .all {
        case .all, .desktop, .gallery: "All Animations"
        case .favorites: "Favorites"
        case let .tag(tag): tag
        }
    }

    var body: some View {
        @Bindable var model = model
        Group {
            if model.items.isEmpty {
                emptyState
            } else if model.collectionLayout == CollectionLayout.grid.rawValue {
                grid
            } else {
                table
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(model.items.count == 1 ? "1 animation" : "\(model.items.count) animations")
        .searchable(text: $model.search, placement: .toolbar, prompt: "Search")
        .toolbar {
            ToolbarItem {
                // Kept in the library's settings, as v0.7.0 did.
                Picker("View", selection: $model.collectionLayout) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(CollectionLayout.grid.rawValue)
                    Label("List", systemImage: "list.bullet").tag(CollectionLayout.list.rawValue)
                }
                .pickerStyle(.segmented)
                .help("Show as grid or list")
            }
            ToolbarItem {
                Button("Import", systemImage: "plus") { model.isImporting = true }
                    .help("Import animations")
            }
            ToolbarItem {
                Button("Inspector", systemImage: "sidebar.trailing") { model.showsInspector.toggle() }
                    .help(model.showsInspector ? "Hide Inspector" : "Show Inspector")
            }
        }
        .inspector(isPresented: $model.showsInspector) {
            MediaInspector().inspectorColumnWidth(min: 260, ideal: 300, max: 400)
        }
        .sheet(item: $model.editing) { CreatorStudioSheet(item: $0) }
        .dropDestination(for: URL.self) { urls, _ in
            model.importFiles(urls)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .quickLookPreview($previewURL, in: model.items.compactMap { model.fileURL(for: $0.id) })
        .onDeleteCommand { pendingDelete = model.selection }
        .confirmationDialog(
            pendingDelete.count == 1 ? "Remove this animation?" : "Remove \(pendingDelete.count) animations?",
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })
        ) {
            Button("Remove from Collection", role: .destructive) { model.delete(pendingDelete) }
        } message: {
            Text("Their overlays leave the desktop too. Your original files are not touched.")
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let renaming { model.rename(renaming.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Layouts

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 168, maximum: 232), spacing: 12)], spacing: 12) {
                ForEach(model.items) { item in
                    MediaCard(item: item, isSelected: model.selection.contains(item.id))
                        .onTapGesture { select(item) }
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            model.addToDesktop(targets(for: item))
                        })
                        .contextMenu { actions(for: targets(for: item)) }
                }
            }
            .padding(20)
        }
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { model.selection = [] }
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.space) { quickLook() }
        .onKeyPress(characters: .init(charactersIn: "a"), phases: .down) { press in
            guard press.modifiers == .command else { return .ignored }
            model.selection = Set(model.items.map(\.id))
            return .handled
        }
    }

    private var table: some View {
        @Bindable var model = model
        return Table(model.items, selection: $model.selection) {
            TableColumn("Name") { item in
                HStack(spacing: 8) {
                    MediaThumbnail(item: item, size: CGSize(width: 32, height: 24))
                    Text(item.displayName).lineLimit(1).truncationMode(.middle)
                    if item.isFavorite {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Favorite")
                    }
                }
            }
            TableColumn("Format") { Text($0.formatLabel) }.width(64)
            TableColumn("Size") { Text($0.sizeLabel).monospacedDigit() }.width(88)
            TableColumn("Frames") { Text("\($0.frameCount)").monospacedDigit() }.width(56)
            TableColumn("Added") { Text($0.createdAt, format: .dateTime.day().month().year()) }.width(96)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            actions(for: ids)
        } primaryAction: { ids in
            model.addToDesktop(ids)
        }
        .onKeyPress(.space) { quickLook() }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.search.isEmpty {
            ContentUnavailableView.search(text: model.search)
        } else if model.sidebar == .favorites {
            ContentUnavailableView(
                "No favorites", systemImage: "heart",
                description: Text("Choose Add to Favorites on an animation to keep it here."))
        } else {
            ContentUnavailableView {
                Label("No animations yet", systemImage: "photo.stack")
            } description: {
                Text("Drag GIF, APNG, WebP, or PNG files here to add them.")
            } actions: {
                Button("Import…") { model.isImporting = true }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private func actions(for ids: Set<String>) -> some View {
        let chosen = model.items.filter { ids.contains($0.id) }
        if !chosen.isEmpty {
            Button("Add to Desktop", systemImage: "macwindow.badge.plus") { model.addToDesktop(ids) }
                .disabled(!chosen.contains { MediaPreviewer.canDraw($0.assetKind) })
            Button("Quick Look", systemImage: "eye") { previewURL = model.fileURL(for: chosen[0].id) }
            if chosen.count == 1 {
                Button("Edit in Creator Studio…", systemImage: "slider.horizontal.3") {
                    model.editing = chosen[0]
                }
                .disabled(!MediaPreviewer.canDraw(chosen[0].assetKind))
            }
            Divider()
            if chosen.allSatisfy(\.isFavorite) {
                Button("Remove from Favorites", systemImage: "heart.slash") { model.setFavorite(ids, false) }
            } else {
                Button("Add to Favorites", systemImage: "heart") { model.setFavorite(ids, true) }
            }
            if chosen.count == 1 {
                Button("Rename…", systemImage: "pencil") {
                    newName = chosen[0].displayName
                    renaming = chosen[0]
                }
            }
            Divider()
            Button("Remove from Collection…", systemImage: "trash", role: .destructive) {
                pendingDelete = ids
            }
        }
    }

    /// A right-clicked or double-clicked item acts with the selection it belongs to.
    private func targets(for item: MediaItem) -> Set<String> {
        model.selection.contains(item.id) ? model.selection : [item.id]
    }

    /// Click selects one, Command-click toggles, Shift-click extends from the last click.
    private func select(_ item: MediaItem) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            model.selection.formSymmetricDifference([item.id])
        } else if flags.contains(.shift),
                  let anchor, let from = model.items.firstIndex(where: { $0.id == anchor }),
                  let to = model.items.firstIndex(where: { $0.id == item.id }) {
            model.selection.formUnion(model.items[min(from, to)...max(from, to)].map(\.id))
            return
        } else {
            model.selection = [item.id]
        }
        anchor = item.id
    }

    private func quickLook() -> KeyPress.Result {
        guard let id = model.items.first(where: { model.selection.contains($0.id) })?.id else {
            return .ignored
        }
        previewURL = previewURL == nil ? model.fileURL(for: id) : nil
        return .handled
    }
}

/// One animation in the grid: plays while the pointer is over it.
private struct MediaCard: View {
    let item: MediaItem
    let isSelected: Bool
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MediaThumbnail(item: item, size: CGSize(width: 216, height: 120), animates: isHovering)
                .frame(maxWidth: .infinity, minHeight: 120)
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 4) {
                Text(item.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Favorite")
                }
            }
            .padding(.top, 4)
            Text("\(item.formatLabel) · \(item.sizeLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(6)
        .background(
            isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.15)) : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { isHovering = $0 }
        .help(item.displayName)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityHint("Double-click to add to the desktop")
    }
}
