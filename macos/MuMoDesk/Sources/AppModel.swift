import AppKit
import MuMoDeskCore
import MuMoDeskEngine
import Observation

/// What the sidebar shows: part of the collection, the desktop, or the Gallery.
enum SidebarItem: Hashable {
    case all, favorites
    case tag(String)
    case desktop, gallery

    var isCollection: Bool {
        switch self {
        case .all, .favorites, .tag: true
        case .desktop, .gallery: false
        }
    }
}

/// The Community Gallery as last loaded.
struct GalleryState {
    var items: [GalleryItem] = []
    var source: GalleryCatalogSource?
    var isLoading = false
    var importing: Set<String> = []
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
    /// Every item in the library by id, whatever the sidebar filters.
    private(set) var library: [String: MediaItem] = [:]
    private(set) var desktop: [OverlayInstance] = []
    private(set) var scenes: [DesktopSceneSummary] = []
    private(set) var settings: AppSettings?
    var gallery = GalleryState()
    var sidebar: SidebarItem? = .all { didSet { if sidebar?.isCollection ?? true { reload() } } }
    var search = "" { didSet { reload() } }
    var selection: Set<String> = []
    var isImporting = false
    /// The item open in Creator Studio.
    var editing: MediaItem?
    var showsInspector = true
    /// Asks for a name before saving the desktop as a scene.
    var isNamingScene = false
    /// Bumped after edits are saved, so previews redraw.
    private(set) var editsRevision = 0
    /// Shown as an alert; nil when there is nothing to say.
    var notice: String?

    private(set) var previewer: MediaPreviewer?
    private var overlays: OverlayController?
    /// One mask store for overlays, thumbnails and Creator Studio: one Vision request per mask.
    private var masks: MaskStore?
    private var core: MuMoDeskCore? {
        if case let .ready(core) = phase { core } else { nil }
    }

    private let dataRoot: String
    var dataRootURL: URL { URL(fileURLWithPath: dataRoot) }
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
            let masks = MaskStore(core: core)
            self.masks = masks
            let overlays = OverlayController(core: core, masks: masks)
            overlays.onError = { [weak self] in self?.notice = Self.message(for: $0) }
            overlays.onChange = { [weak self] in self?.reloadDesktop() }
            self.overlays = overlays
            previewer = MediaPreviewer(core: core, masks: masks)
            let settings = try await Task.detached { try core.getSettings() }.value
            apply(settings)
            phase = .ready(core)
            reload()
            reloadDesktop()
            // As in v0.7.0, overlays stay off the desktop at launch when restoring is turned off.
            if settings.restoreOverlays { await overlays.sync() }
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
        case .all, .desktop, .gallery: break
        case .favorites: query.favoriteOnly = true
        case let .tag(tag): query.tag = tag
        }
        let all = LibraryQuery(
            search: nil, assetKind: nil, mediaFormat: nil, favoriteOnly: false, tag: nil,
            limit: nil, offset: 0)
        let visible = query
        perform { core in
            let page = try core.listMedia(query: visible)
            return (page.items, try core.listMedia(query: all).items)
        } then: { [weak self] (items: [MediaItem], everything: [MediaItem]) in
            guard let self else { return }
            self.items = items
            library = Dictionary(uniqueKeysWithValues: everything.map { ($0.id, $0) })
            tags = Set(everything.flatMap(\.tags)).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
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
        changeDesktop { core in try ids.forEach { _ = try core.deleteMedia(id: $0) } } then: { [weak self] in
            self?.reload()
        }
    }

    /// Puts each item on the desktop, cascading from the top left of the main display.
    func addToDesktop(_ ids: Set<String>) {
        let drawable = items.filter { ids.contains($0.id) && MediaPreviewer.canDraw($0.assetKind) }
        guard !drawable.isEmpty else { return }
        let visible = NSScreen.main?.visibleFrame ?? .zero
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let origin = CGPoint(x: visible.minX + 80, y: primaryHeight - visible.maxY + 80)
        changeDesktop { core in
            let existing = try core.listOverlays().filter(\.isActive).count
            for (index, item) in drawable.enumerated() {
                let step = Double(existing + index) * OverlayLayout.duplicateOffset
                _ = try core.createOverlay(input: NewOverlay(
                    mediaId: item.id, monitorId: nil, x: origin.x + step, y: origin.y + step))
            }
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
        return try await CreatorModel.load(core: core, item: item, masks: masks)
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

    // MARK: Desktop

    func reloadDesktop() {
        perform { core in
            (try core.listOverlays().sorted { $0.zOrder < $1.zOrder }, try core.listDesktopScenes())
        } then: { [weak self] (overlays: [OverlayInstance], scenes: [DesktopSceneSummary]) in
            self?.desktop = overlays
            self?.scenes = scenes
        }
    }

    func updateOverlay(_ id: String, _ patch: OverlayPatch) {
        changeDesktop { core in _ = try core.updateOverlay(id: id, patch: patch) }
    }

    func removeOverlay(_ id: String) {
        changeDesktop { core in try core.removeOverlay(id: id) }
    }

    /// Changes every overlay at once: play or pause, show or hide, lock or unlock clicks.
    func patchAllOverlays(_ patch: OverlayBatchPatch) {
        changeDesktop { core in _ = try core.patchAllOverlays(patch: patch) }
    }

    func clearDesktop() {
        changeDesktop { core in try core.listOverlays().forEach { try core.removeOverlay(id: $0.id) } }
    }

    var isAnyOverlayPlaying: Bool { desktop.contains { $0.isActive && $0.isPlaying } }
    var isAnyOverlayShown: Bool { desktop.contains(where: \.isActive) }

    // MARK: Scenes

    func saveScene(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let displays = Display.connected()
        changeDesktop { core in
            _ = try core.createDesktopScene(
                name: name, items: try DesktopScenes.capture(core.listOverlays(), displays: displays))
        }
    }

    /// Replaces the scene's snapshot with the desktop as it is now.
    func updateScene(_ id: String) {
        let displays = Display.connected()
        changeDesktop { core in
            _ = try core.updateDesktopScene(
                id: id, items: try DesktopScenes.capture(core.listOverlays(), displays: displays))
        }
    }

    /// Replaces the overlays on the desktop with the scene's.
    func applyScene(_ id: String) {
        let displays = Display.connected()
        changeDesktop { core in
            let scene = try core.desktopScene(id: id)
            _ = try core.replaceOverlays(
                replacements: try DesktopScenes.replacements(for: scene, displays: displays, core: core))
        }
    }

    func renameScene(_ id: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        changeDesktop { core in _ = try core.renameDesktopScene(id: id, name: name) }
    }

    func duplicateScene(_ id: String) {
        changeDesktop { core in _ = try core.duplicateDesktopScene(id: id) }
    }

    func deleteScene(_ id: String) {
        changeDesktop { core in try core.deleteDesktopScene(id: id) }
    }

    /// Runs a library change, then brings the overlay windows and the Desktop view in step.
    private func changeDesktop(
        _ work: @escaping @Sendable (MuMoDeskCore) throws -> Void,
        then done: @escaping @MainActor () -> Void = {}
    ) {
        perform(work) { [weak self] in
            guard let self else { return }
            done()
            reloadDesktop()
            Task { await self.overlays?.sync() }
        }
    }

    // MARK: Gallery

    func loadGallery(refresh: Bool = false) {
        guard !gallery.isLoading, refresh || gallery.items.isEmpty else { return }
        gallery.isLoading = true
        Task {
            await performAsync { core in try core.galleryCatalog(refresh: refresh) } then: { [weak self] loaded in
                self?.gallery.items = loaded.catalog.items
                self?.gallery.source = loaded.source
            }
            gallery.isLoading = false
        }
    }

    /// The Gallery preview on disk, downloaded on first request.
    func galleryPreview(_ id: String) async -> URL? {
        guard let core else { return nil }
        return try? await Task.detached(priority: .utility) {
            URL(fileURLWithPath: try core.galleryPreviewPath(itemId: id))
        }.value
    }

    func importGalleryItem(_ id: String) {
        gallery.importing.insert(id)
        Task {
            await performAsync { core in try core.importGalleryItem(itemId: id) } then: { [weak self] _ in
                self?.reload()
            }
            gallery.importing.remove(id)
        }
    }

    // MARK: Settings

    /// Shows the change at once and saves it; a value the library refuses is put back.
    /// Saves run one after another, so a quick series of changes cannot land out of order.
    func updateSettings(_ change: (inout AppSettings) -> Void) {
        guard let core, let previous = settings else { return }
        var next = previous
        change(&next)
        apply(next)
        let (wanted, earlier) = (next, settingsSave)
        settingsSave = Task {
            await earlier?.value
            do {
                let saved = try await Task.detached { try core.updateSettings(settings: wanted) }.value
                if settings == wanted { apply(saved) }
            } catch {
                apply(previous)
                notice = Self.message(for: error)
            }
        }
    }

    private var settingsSave: Task<Void, Never>?

    /// Waits for settings changes still being saved; for tests.
    func settingsSaved() async { await settingsSave?.value }

    private func apply(_ settings: AppSettings) {
        self.settings = settings
        NSApp?.appearance = settings.theme == "dark" ? NSAppearance(named: .darkAqua) : nil
    }

    var collectionLayout: String {
        get { settings?.collectionView ?? "grid" }
        set { updateSettings { $0.collectionView = newValue } }
    }

    func clearGeneratedCache() {
        perform { core in try core.clearGeneratedCache() } then: { [weak self] in
            guard let self else { return }
            editsRevision += 1
            Task { await self.overlays?.sync() }
        }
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

    /// `perform` that can be awaited, for work that shows its own progress.
    private func performAsync<T: Sendable>(
        _ work: @escaping @Sendable (MuMoDeskCore) throws -> T,
        then done: @MainActor (T) -> Void
    ) async {
        guard let core else { return }
        do {
            done(try await Task.detached(priority: .userInitiated) { try work(core) }.value)
        } catch {
            notice = Self.message(for: error)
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
