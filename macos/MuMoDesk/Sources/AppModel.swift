import AppKit
import MuMoDeskCore
import MuMoDeskEngine
import Observation

/// Which part of the collection the sidebar shows.
enum SidebarItem: Hashable {
    case all, favorites
    case tag(String)
}

/// The app's state: the open library, the visible collection, and the desktop overlays.
@MainActor @Observable
final class AppModel {
    enum Phase {
        case starting
        case ready(MuMoDeskCore)
        case failed(String)
    }

    private(set) var phase: Phase = .starting
    private(set) var items: [MediaItem] = []
    private(set) var tags: [String] = []
    var sidebar: SidebarItem? = .all { didSet { reload() } }
    var search = "" { didSet { reload() } }
    var selection: Set<String> = []
    var isImporting = false
    /// The item open in Creator Studio.
    var editing: MediaItem?
    var showsInspector = true
    /// Bumped after edits are saved, so previews redraw.
    private(set) var editsRevision = 0
    /// Shown as an alert; nil when there is nothing to say.
    var notice: String?

    private(set) var previewer: MediaPreviewer?
    private var overlays: OverlayController?
    private var core: MuMoDeskCore? {
        if case let .ready(core) = phase { core } else { nil }
    }

    private let dataRoot: String
    private let legacyRoot: String

    /// `-MuMoDeskDataRoot <folder>` and `-MuMoDeskLegacyRoot <folder>` point a development run at
    /// copies instead of the real libraries.
    init(
        dataRoot: String? = UserDefaults.standard.string(forKey: "MuMoDeskDataRoot"),
        legacyRoot: String? = UserDefaults.standard.string(forKey: "MuMoDeskLegacyRoot")
    ) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.dataRoot = dataRoot ?? support.appendingPathComponent("app.mumodesk.desktop").path
        self.legacyRoot = legacyRoot ?? support.appendingPathComponent("app.lumadesk.desktop").path
    }

    /// Opens the library, bringing a LumaDesk library over once, and restores the overlays.
    func start() async {
        guard case .starting = phase else { return }
        let (dataRoot, legacyRoot) = (dataRoot, legacyRoot)
        do {
            let core = try await Task.detached(priority: .userInitiated) {
                _ = try migrateLegacyData(legacyRoot: legacyRoot, dataRoot: dataRoot)
                return try MuMoDeskCore.open(dataRoot: dataRoot)
            }.value
            let overlays = OverlayController(core: core)
            overlays.onError = { [weak self] in self?.notice = Self.message(for: $0) }
            self.overlays = overlays
            previewer = MediaPreviewer(core: core)
            phase = .ready(core)
            reload()
            await overlays.sync()
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    func reload() {
        guard core != nil else { return }
        var query = LibraryQuery(
            search: search.isEmpty ? nil : search, assetKind: nil, mediaFormat: nil,
            favoriteOnly: false, tag: nil, limit: nil, offset: 0)
        switch sidebar ?? .all {
        case .all: break
        case .favorites: query.favoriteOnly = true
        case let .tag(tag): query.tag = tag
        }
        let all = LibraryQuery(
            search: nil, assetKind: nil, mediaFormat: nil, favoriteOnly: false, tag: nil,
            limit: nil, offset: 0)
        let visible = query
        perform { core in
            let page = try core.listMedia(query: visible)
            let tags = Set(try core.listMedia(query: all).items.flatMap(\.tags)).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            return (page.items, tags)
        } then: { [weak self] (items: [MediaItem], tags: [String]) in
            guard let self else { return }
            self.items = items
            self.tags = tags
            selection.formIntersection(items.map(\.id))
            if case let .tag(tag) = sidebar, !tags.contains(tag) { sidebar = .all }
        }
    }

    func importFiles(_ urls: [URL]) {
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        perform { core in core.importPaths(paths: paths) } then: { [weak self] report in
            guard let self else { return }
            reload()
            if !report.failures.isEmpty {
                notice = report.failures.map {
                    "\(URL(fileURLWithPath: $0.path).lastPathComponent): \($0.message)"
                }.joined(separator: "\n")
            }
        }
    }

    func setFavorite(_ ids: Set<String>, _ favorite: Bool) {
        perform { core in try ids.forEach { _ = try core.setFavorite(id: $0, favorite: favorite) } }
            then: { [weak self] in self?.reload() }
    }

    func rename(_ id: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        perform { core in _ = try core.renameMedia(id: id, name: name) }
            then: { [weak self] in self?.reload() }
    }

    /// Removes the items and their overlays; the files on disk outside the library stay.
    func delete(_ ids: Set<String>) {
        perform { core in try ids.forEach { _ = try core.deleteMedia(id: $0) } } then: { [weak self] in
            guard let self else { return }
            reload()
            Task { await self.overlays?.sync() }
        }
    }

    /// Puts each item on the desktop, cascading from the top left of the main display.
    func addToDesktop(_ ids: Set<String>) {
        let drawable = items.filter { ids.contains($0.id) && MediaPreviewer.canDraw($0.assetKind) }
        guard !drawable.isEmpty else { return }
        let visible = NSScreen.main?.visibleFrame ?? .zero
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let origin = CGPoint(x: visible.minX + 80, y: primaryHeight - visible.maxY + 80)
        perform { core in
            let existing = try core.listOverlays().filter(\.isActive).count
            for (index, item) in drawable.enumerated() {
                let step = Double(existing + index) * OverlayLayout.duplicateOffset
                _ = try core.createOverlay(input: NewOverlay(
                    mediaId: item.id, monitorId: nil, x: origin.x + step, y: origin.y + step))
            }
        } then: { [weak self] in
            Task { await self?.overlays?.sync() }
        }
    }

    /// Opens Creator Studio for the one selected item that the engine can draw.
    func editSelection() {
        guard selection.count == 1,
              let item = items.first(where: { selection.contains($0.id) }),
              MediaPreviewer.canDraw(item.assetKind) else { return }
        editing = item
    }

    func replaceTags(_ id: String, _ tags: [String]) {
        perform { core in _ = try core.replaceTags(id: id, tags: tags) }
            then: { [weak self] in self?.reload() }
    }

    /// Loads an item into a Creator Studio session.
    func creator(for item: MediaItem) async throws -> CreatorModel {
        guard let core else { throw CancellationError() }
        return try await CreatorModel.load(core: core, item: item)
    }

    /// Saves Creator Studio changes, then redraws previews and the item's overlays.
    func save(_ changes: CreatorChangesInput) async throws {
        guard let core else { return }
        _ = try await Task.detached(priority: .userInitiated) {
            try core.saveCreatorChanges(input: changes)
        }.value
        editsRevision += 1
        reload()
        await overlays?.sync()
    }

    func fileURL(for id: String) -> URL? {
        (try? core?.managedMediaPath(id: id)).map(URL.init(fileURLWithPath:))
    }

    /// Runs `work` off the main actor, then `done` back on it; errors become a notice.
    private func perform<T: Sendable>(
        _ work: @escaping @Sendable (MuMoDeskCore) throws -> T,
        then done: @escaping @MainActor (T) -> Void
    ) {
        guard let core else { return }
        Task {
            do {
                let value = try await Task.detached(priority: .userInitiated) { try work(core) }.value
                done(value)
            } catch {
                notice = Self.message(for: error)
            }
        }
    }

    static func message(for error: Error) -> String {
        if case let .Core(_, message, _) = error as? MuMoDeskError { message } else {
            error.localizedDescription
        }
    }
}

extension MediaItem {
    var formatLabel: String {
        switch mediaFormat {
        case .gif: "GIF"
        case .apng: "APNG"
        case .webp: "WebP"
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .mp4: "MP4"
        case .webm: "WebM"
        case .mp3: "MP3"
        case .wav: "WAV"
        case .ogg: "OGG"
        }
    }

    var sizeLabel: String { "\(width) × \(height)" }
}
