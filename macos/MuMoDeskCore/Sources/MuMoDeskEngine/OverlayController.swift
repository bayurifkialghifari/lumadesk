import AppKit
import MuMoDeskCore
import os

/// Keeps one `OverlayPanel` per active overlay in step with the library.
///
/// Call `sync()` after anything changes overlays, edit recipes, or sprite sequences. Decoding and
/// rendering run off the main actor; core reads and writes run there too, never on the main thread.
@MainActor
public final class OverlayController {
    /// Called after the controller itself changed overlays (HUD actions, drags).
    public var onChange: (() -> Void)?
    public var onError: ((Error) -> Void)?

    private let core: MuMoDeskCore
    private let renderer = EditRenderer()
    private let masks: MaskStore
    private var panels: [String: Entry] = [:]
    /// Renders by key, shared by overlays that show the same pixels (one set of frames in memory,
    /// one render); dropped, and stopped if still running, once no overlay uses them.
    private var renders: [RenderKey: Task<([IOSurface], PlaybackSchedule), Error>] = [:]
    private static let log = Logger(subsystem: "app.mumodesk.desktop", category: "overlays")

    private struct Entry {
        let panel: OverlayPanel
        var renderKey: RenderKey?
        var task: Task<Void, Never>?
    }

    /// Anything that changes the pixels; other overlay fields are applied without re-decoding.
    struct RenderKey: Hashable, Sendable {
        let mediaId: String
        let width: Double
        let recipe: Date
        let sprite: Date?
        let speed: Double
        let backingScale: Double
        let background: BackgroundMode
    }

    private let lifecycle: LifecycleMonitor

    /// Pauses every overlay while the screens sleep, the user session is switched away, or Low
    /// Power Mode is on.
    /// Pass the app's one `masks` so overlays and previews share single-flight mask making.
    public init(
        core: MuMoDeskCore, masks: MaskStore? = nil, lifecycle: LifecycleMonitor = LifecycleMonitor()
    ) {
        self.core = core
        self.masks = masks ?? MaskStore(core: core)
        self.lifecycle = lifecycle
        lifecycle.onChange = { [weak self] paused in
            guard let self else { return }
            for entry in panels.values { entry.panel.systemPaused = paused }
        }
    }

    public var overlayIDs: [String] { Array(panels.keys) }

    /// Shows, updates, and hides panels to match the active overlays in the library.
    public func sync() async {
        let core = core
        let loaded: [(OverlayInstance, OverlaySource)]
        do {
            loaded = try await Task.detached {
                try core.listOverlays().filter(\.isActive).map { overlay in
                    (overlay, try OverlaySource.load(core: core, mediaId: overlay.mediaId))
                }
            }.value
        } catch {
            report(error)
            return
        }

        let wanted = Set(loaded.map(\.0.id))
        for (id, entry) in panels where !wanted.contains(id) {
            entry.task?.cancel()
            entry.panel.orderOut(nil)
            panels[id] = nil
        }
        let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? 0)
        for (overlay, source) in loaded.sorted(by: { $0.0.zOrder < $1.0.zOrder }) {
            var entry = panels[overlay.id] ?? makeEntry(id: overlay.id)
            let size = OverlayLayout.size(width: overlay.width, contentSize: source.editedSize)
            let frame = OverlayLayout.frame(
                x: overlay.x, y: overlay.y, size: size, primaryHeight: primaryHeight)
            entry.panel.setFrameWithoutSaving(frame)
            entry.panel.apply(OverlayAppearance(
                isPlaying: overlay.isPlaying, flipHorizontal: overlay.flipHorizontal,
                removeBackground: overlay.removeBackground, clickThrough: overlay.clickThrough,
                opacity: overlay.opacity))
            entry.panel.orderFrontRegardless()

            let backingScale = Double(entry.panel.screen?.backingScaleFactor ?? 2)
            let key = RenderKey(
                mediaId: overlay.mediaId, width: size.width, recipe: source.recipe.updatedAt,
                sprite: source.sprite?.updatedAt, speed: overlay.speed, backingScale: backingScale,
                background: BackgroundMode(
                    recipe: source.recipe.backgroundRemoval,
                    quickEdgeRemoval: overlay.removeBackground))
            if entry.renderKey != key {
                entry.renderKey = key
                entry.task?.cancel()
                entry.task = render(panel: entry.panel, source: source, key: key)
            }
            panels[overlay.id] = entry
        }
        let used = Set(panels.values.compactMap(\.renderKey))
        for (key, render) in renders where !used.contains(key) {
            render.cancel()
            renders[key] = nil
        }
    }

    /// Waits for every pending render; for tests and the demo.
    public func waitForRendering() async {
        for entry in panels.values { await entry.task?.value }
    }

    func panel(for id: String) -> OverlayPanel? { panels[id]?.panel }

    private func makeEntry(id: String) -> Entry {
        let panel = OverlayPanel()
        panel.onAction = { [weak self] action in self?.perform(action, on: id) }
        panel.onMoved = { [weak self] frame in self?.moved(id, to: frame) }
        panel.systemPaused = lifecycle.isPaused
        return Entry(panel: panel)
    }

    private func render(panel: OverlayPanel, source: OverlaySource, key: RenderKey) -> Task<Void, Never> {
        let (renderer, masks) = (renderer, masks)
        let shared = renders[key] ?? Task.detached(priority: .userInitiated) {
            let (images, schedule) = try await source.render(
                renderer: renderer, masks: masks, background: key.background,
                width: key.width, speed: key.speed, backingScale: key.backingScale)
            return (try images.map(FrameSurface.make), schedule)
        }
        renders[key] = shared
        return Task { [weak self] in
            do {
                let (frames, schedule) = try await shared.value
                guard !Task.isCancelled else { return }
                panel.show(frames: frames, schedule: schedule)
            } catch is CancellationError {
                // No overlay wants these frames any more.
            } catch {
                self?.report(error)
            }
        }
    }

    private func perform(_ action: OverlayAction, on id: String) {
        let core = core
        Task {
            do {
                try await Task.detached {
                    let overlay = try core.overlay(id: id)
                    switch action {
                    case .togglePlayback:
                        _ = try core.updateOverlay(id: id, patch: .init(isPlaying: !overlay.isPlaying))
                    case .flip:
                        _ = try core.updateOverlay(
                            id: id, patch: .init(flipHorizontal: !overlay.flipHorizontal))
                    case .toggleQuickEdgeRemoval:
                        _ = try core.updateOverlay(
                            id: id, patch: .init(removeBackground: !overlay.removeBackground))
                    case .toggleClickThrough:
                        _ = try core.updateOverlay(
                            id: id, patch: .init(clickThrough: !overlay.clickThrough))
                    case .duplicate:
                        _ = try core.duplicateOverlay(
                            id: id, x: overlay.x + OverlayLayout.duplicateOffset,
                            y: overlay.y + OverlayLayout.duplicateOffset)
                    case .close:
                        try core.removeOverlay(id: id)
                    }
                }.value
                await sync()
                onChange?()
            } catch {
                report(error)
            }
        }
    }

    private func moved(_ id: String, to frame: CGRect) {
        let core = core
        let position = OverlayLayout.position(
            of: frame, primaryHeight: Double(NSScreen.screens.first?.frame.height ?? 0))
        Task {
            do {
                _ = try await Task.detached {
                    try core.updateOverlay(id: id, patch: .init(x: position.x, y: position.y))
                }.value
                onChange?()
            } catch {
                report(error)
            }
        }
    }

    private func report(_ error: Error) {
        Self.log.error("Overlay update failed: \(String(describing: error), privacy: .public)")
        onError?(error)
    }
}

/// Everything needed to draw one media item, read from the library in one go.
struct OverlaySource: Sendable {
    let mediaId: String
    let contentHash: String
    let url: URL
    /// The library folder: managed media always live in `<data root>/media/`.
    var dataRoot: URL { url.deletingLastPathComponent().deletingLastPathComponent() }
    let recipe: EditRecipe
    let sprite: SpriteSequence?
    /// The whole image; a sprite sheet's frames are one grid cell of it.
    let imageSize: CGSize

    var frameSize: CGSize {
        guard let sprite else { return imageSize }
        return CGSize(
            width: (imageSize.width / Double(max(sprite.columns, 1))).rounded(.down),
            height: (imageSize.height / Double(max(sprite.rows, 1))).rounded(.down))
    }

    private static let log = Logger(subsystem: "app.mumodesk.desktop", category: "masks")

    var editedSize: CGSize { EditGeometry.editedSize(recipe: recipe, frameSize: frameSize) }

    static func load(core: MuMoDeskCore, mediaId: String) throws -> OverlaySource {
        let item = try core.mediaItem(id: mediaId)
        let sprite = try core.spriteSequence(id: mediaId)
        return OverlaySource(
            mediaId: mediaId, contentHash: item.contentHash,
            url: URL(fileURLWithPath: try core.managedMediaPath(id: mediaId)),
            recipe: try core.editRecipe(id: mediaId), sprite: sprite,
            imageSize: CGSize(width: Double(item.width), height: Double(item.height)))
    }

    /// Decodes, masks, and edits every frame at the crop-aware scale for `width` points.
    func render(
        renderer: EditRenderer, masks: MaskStore, background: BackgroundMode, width: Double,
        speed: Double, backingScale: Double, only index: Int? = nil
    ) async throws -> ([CGImage], PlaybackSchedule) {
        let media = try MediaFrames(url: url, sprite: sprite)
        let scale = FrameBudget.scale(
            EditGeometry.decodeScale(
                recipe: recipe, frameSize: media.frameSize, displayWidth: width,
                backingScale: backingScale),
            editedSize: editedSize, frameCount: media.frameCount)
        var frames: [CGImage] = []
        let indices = index.map { [min($0, media.frameCount - 1)] } ?? Array(0..<media.frameCount)
        frames.reserveCapacity(indices.count)
        for index in indices {
            try Task.checkCancellation()
            let frame = try media.frame(at: index, scale: scale)
            let mask = await self.mask(for: frame, index: index, background: background, masks: masks)
            frames.append(try renderer.render(
                frame: frame, frameSize: media.frameSize, recipe: recipe, mask: mask))
        }
        let schedule = PlaybackSchedule(
            durationsMs: media.durationsMs, speed: speed, mode: sprite?.playbackMode ?? .loop)
        return (frames, schedule)
    }

    /// A Vision mask when asked for, else (or when Vision finds or manages nothing) the edge mask,
    /// as v0.7.0 fell back to edge removal until its AI masks were ready.
    func mask(
        for frame: CGImage, index: Int, background: BackgroundMode, masks: MaskStore
    ) async -> CGImage? {
        switch background {
        case .none:
            return nil
        case .edge:
            return EdgeMask.make(for: frame)
        case let .ai(quality):
            do {
                if let mask = try await masks.mask(for: self, index: index, quality: quality) {
                    return mask
                }
            } catch {
                Self.log.error("Vision mask failed: \(String(describing: error), privacy: .public)")
            }
            return EdgeMask.make(for: frame)
        }
    }
}

extension OverlayPatch {
    /// A patch that changes only the given fields.
    public init(
        x: Double? = nil, y: Double? = nil, width: Double? = nil, opacity: Double? = nil,
        speed: Double? = nil, flipHorizontal: Bool? = nil, removeBackground: Bool? = nil,
        clickThrough: Bool? = nil, isPlaying: Bool? = nil, isActive: Bool? = nil
    ) {
        self.init(
            monitorId: nil, x: x, y: y, width: width, opacity: opacity, speed: speed,
            flipHorizontal: flipHorizontal, removeBackground: removeBackground,
            clickThrough: clickThrough, isPlaying: isPlaying, zOrder: nil, isActive: isActive)
    }
}

