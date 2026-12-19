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
    private var panels: [String: Entry] = [:]
    private static let log = Logger(subsystem: "app.mumodesk.desktop", category: "overlays")

    private struct Entry {
        let panel: OverlayPanel
        var renderKey: RenderKey?
        var task: Task<Void, Never>?
    }

    /// Anything that changes the pixels; other overlay fields are applied without re-decoding.
    struct RenderKey: Equatable, Sendable {
        let mediaId: String
        let width: Double
        let recipe: Date
        let sprite: Date?
        let speed: Double
        let backingScale: Double
    }

    public init(core: MuMoDeskCore) {
        self.core = core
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
                // Quick edge removal and AI masks are drawn from Tahap 3c on.
                removeBackground: overlay.removeBackground, clickThrough: overlay.clickThrough,
                opacity: overlay.opacity))
            entry.panel.orderFrontRegardless()

            let backingScale = Double(entry.panel.screen?.backingScaleFactor ?? 2)
            let key = RenderKey(
                mediaId: overlay.mediaId, width: size.width, recipe: source.recipe.updatedAt,
                sprite: source.sprite?.updatedAt, speed: overlay.speed, backingScale: backingScale)
            if entry.renderKey != key {
                entry.renderKey = key
                entry.task?.cancel()
                entry.task = render(
                    panel: entry.panel, source: source, width: size.width,
                    speed: overlay.speed, backingScale: backingScale)
            }
            panels[overlay.id] = entry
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
        return Entry(panel: panel)
    }

    private func render(
        panel: OverlayPanel, source: OverlaySource, width: Double, speed: Double,
        backingScale: Double
    ) -> Task<Void, Never> {
        let renderer = renderer
        return Task { [weak self] in
            do {
                let (frames, schedule) = try await Task.detached(priority: .userInitiated) {
                    try source.render(
                        renderer: renderer, width: width, speed: speed, backingScale: backingScale)
                }.value
                guard !Task.isCancelled else { return }
                panel.show(frames: frames, schedule: schedule)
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
    let url: URL
    let recipe: EditRecipe
    let sprite: SpriteSequence?
    let frameSize: CGSize

    var editedSize: CGSize { EditGeometry.editedSize(recipe: recipe, frameSize: frameSize) }

    static func load(core: MuMoDeskCore, mediaId: String) throws -> OverlaySource {
        let item = try core.mediaItem(id: mediaId)
        let sprite = try core.spriteSequence(id: mediaId)
        let frameSize = sprite.map {
            CGSize(
                width: Double(item.width / max($0.columns, 1)),
                height: Double(item.height / max($0.rows, 1)))
        } ?? CGSize(width: Double(item.width), height: Double(item.height))
        return OverlaySource(
            url: URL(fileURLWithPath: try core.managedMediaPath(id: mediaId)),
            recipe: try core.editRecipe(id: mediaId), sprite: sprite, frameSize: frameSize)
    }

    /// Decodes and edits every frame at the crop-aware scale for `width` points.
    func render(
        renderer: EditRenderer, width: Double, speed: Double, backingScale: Double
    ) throws -> ([CGImage], PlaybackSchedule) {
        let media = try MediaFrames(url: url, sprite: sprite)
        let scale = FrameBudget.scale(
            EditGeometry.decodeScale(
                recipe: recipe, frameSize: media.frameSize, displayWidth: width,
                backingScale: backingScale),
            editedSize: editedSize, frameCount: media.frameCount)
        let frames = try (0..<media.frameCount).map { index in
            try Task.checkCancellation()
            return try renderer.render(
                frame: try media.frame(at: index, scale: scale), frameSize: media.frameSize,
                recipe: recipe)
        }
        let schedule = PlaybackSchedule(
            durationsMs: media.durationsMs, speed: speed, mode: sprite?.playbackMode ?? .loop)
        return (frames, schedule)
    }
}

extension OverlayPatch {
    /// A patch that changes only the given fields.
    init(
        x: Double? = nil, y: Double? = nil, flipHorizontal: Bool? = nil,
        removeBackground: Bool? = nil, clickThrough: Bool? = nil, isPlaying: Bool? = nil
    ) {
        self.init(
            monitorId: nil, x: x, y: y, width: nil, opacity: nil, speed: nil,
            flipHorizontal: flipHorizontal, removeBackground: removeBackground,
            clickThrough: clickThrough, isPlaying: isPlaying, zOrder: nil, isActive: nil)
    }
}
