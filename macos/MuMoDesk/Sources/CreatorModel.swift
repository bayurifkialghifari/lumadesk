import CoreGraphics
import Foundation
import MuMoDeskCore
import MuMoDeskEngine
import Observation

/// One Creator Studio session: a draft recipe and sprite grid with a live preview of one frame.
/// Nothing reaches the library until `changes` is saved.
@MainActor @Observable
final class CreatorModel {
    static let maxSpriteCells = 64

    let item: MediaItem
    var recipe: EditRecipe { didSet { refresh() } }
    /// Only still images can be cut into frames; the library refuses the rest.
    var spriteEnabled: Bool {
        didSet {
            if spriteEnabled, !canUseSprite { spriteEnabled = false }
            clampCrop()
            refresh()
        }
    }
    var columns: Int { didSet { clampSprite() } }
    var rows: Int { didSet { clampSprite() } }
    var spriteFrames: Int { didSet { clampSprite() } }
    var frameDurationMs: Int { didSet { clampSprite() } }
    var playbackMode: SpritePlaybackMode { didSet { refresh() } }
    var frameIndex = 0 { didSet { if frameIndex != oldValue { refresh() } } }

    private(set) var frameTotal = 1
    private(set) var image: CGImage?
    private(set) var isRendering = false
    private(set) var renderError: String?

    /// The preview's size on screen; set by the view.
    var displayWidth: Double = 480 { didSet { if abs(displayWidth - oldValue) > 1 { refresh() } } }
    var backingScale: Double = 2

    private let savedRecipe: EditRecipe
    private let savedSprite: SpriteSequence?
    private let preview: CreatorPreview
    private var renderTask: Task<Void, Never>?

    var canUseSprite: Bool { item.assetKind == .still || item.assetKind == .spriteSheet }

    var hasChanges: Bool {
        let spriteChanged = switch (draftSprite, savedSprite) {
        case (nil, nil): false
        case let (draft?, saved): !draft.sameGrid(as: saved)
        case (nil, _?): true
        }
        return spriteChanged || !recipe.sameEdits(as: savedRecipe)
    }

    /// The size crop values are expressed in: one sprite cell, or the whole image.
    var frameSize: (width: Int, height: Int) {
        guard spriteEnabled else { return (Int(item.width), Int(item.height)) }
        return (max(1, Int(item.width) / columns), max(1, Int(item.height) / rows))
    }

    var draftSprite: SpriteSequence? {
        guard spriteEnabled else { return nil }
        return SpriteSequence(
            mediaId: item.id, columns: UInt32(columns), rows: UInt32(rows),
            frameCount: UInt32(spriteFrames), frameDurationMs: UInt32(frameDurationMs),
            playbackMode: playbackMode, updatedAt: Date())
    }

    static func load(core: MuMoDeskCore, item: MediaItem, masks: MaskStore?) async throws -> CreatorModel {
        let id = item.id
        let (recipe, sprite, preview) = try await Task.detached(priority: .userInitiated) {
            (try core.editRecipe(id: id), try core.spriteSequence(id: id),
             try CreatorPreview(core: core, mediaId: id, masks: masks))
        }.value
        return CreatorModel(item: item, recipe: recipe, sprite: sprite, preview: preview)
    }

    private init(item: MediaItem, recipe: EditRecipe, sprite: SpriteSequence?, preview: CreatorPreview) {
        self.item = item
        self.recipe = recipe
        savedRecipe = recipe
        savedSprite = sprite
        self.preview = preview
        spriteEnabled = sprite != nil
        columns = Int(sprite?.columns ?? 4)
        rows = Int(sprite?.rows ?? 4)
        spriteFrames = Int(sprite?.frameCount ?? 16)
        frameDurationMs = Int(sprite?.frameDurationMs ?? 100)
        playbackMode = sprite?.playbackMode ?? .loop
        clampSprite()
    }

    // MARK: Editing

    func rotate(clockwise: Bool) {
        recipe.rotationDegrees = Int16((Int(recipe.rotationDegrees) + (clockwise ? 90 : 270)) % 360)
    }

    /// Turning crop on starts with the centered 80% that v0.7.0 used.
    var cropEnabled: Bool {
        get { recipe.crop != nil }
        set {
            let (width, height) = frameSize
            recipe.crop = newValue ? CropRect(
                x: (Double(width) * 0.1).rounded(), y: (Double(height) * 0.1).rounded(),
                width: max(1, (Double(width) * 0.8).rounded()),
                height: max(1, (Double(height) * 0.8).rounded())) : nil
        }
    }

    func setCrop(_ field: WritableKeyPath<CropRect, Double>, _ value: Double) {
        guard var crop = recipe.crop else { return }
        crop[keyPath: field] = value.rounded()
        recipe.crop = crop
        clampCrop()
    }

    func resetEdits() {
        recipe = EditRecipe(
            mediaId: item.id, crop: nil, rotationDegrees: 0, flipHorizontal: false,
            backgroundRemoval: .none, brightness: 1, contrast: 1, saturation: 1,
            updatedAt: recipe.updatedAt)
    }

    var changes: CreatorChangesInput {
        CreatorChangesInput(
            mediaId: item.id,
            recipe: EditRecipePatch(
                crop: .some(recipe.crop), rotationDegrees: recipe.rotationDegrees,
                flipHorizontal: recipe.flipHorizontal, backgroundRemoval: recipe.backgroundRemoval,
                brightness: recipe.brightness, contrast: recipe.contrast,
                saturation: recipe.saturation),
            spriteSequence: draftSprite.map {
                SpriteSequenceInput(
                    mediaId: item.id, columns: $0.columns, rows: $0.rows, frameCount: $0.frameCount,
                    frameDurationMs: $0.frameDurationMs, playbackMode: $0.playbackMode)
            },
            clearSpriteSequence: !spriteEnabled && savedSprite != nil)
    }

    // MARK: Limits, as v0.7.0 applied them

    private func clampSprite() {
        let columns = min(max(columns, 1), min(Self.maxSpriteCells, Int(item.width)))
        let rows = min(max(rows, 1), min(Self.maxSpriteCells, Int(item.height)))
        let frames = min(max(spriteFrames, 1), columns * rows)
        let duration = min(max(frameDurationMs, 10), 60_000)
        // Writing back only what changed keeps didSet from looping.
        if columns != self.columns { self.columns = columns }
        if rows != self.rows { self.rows = rows }
        if frames != spriteFrames { spriteFrames = frames }
        if duration != frameDurationMs { frameDurationMs = duration }
        clampCrop()
        refresh()
    }

    private func clampCrop() {
        guard let crop = recipe.crop else { return }
        let (width, height) = (Double(frameSize.width), Double(frameSize.height))
        let x = min(max(0, crop.x), width - 1)
        let y = min(max(0, crop.y), height - 1)
        let clamped = CropRect(
            x: x, y: y, width: min(max(1, crop.width), width - x),
            height: min(max(1, crop.height), height - y))
        if clamped != crop { recipe.crop = clamped }
    }

    // MARK: Preview

    /// Redraws the current frame; a newer request cancels the one in flight.
    func refresh() {
        renderTask?.cancel()
        let (recipe, sprite, index) = (recipe, draftSprite, frameIndex)
        let (width, scale, preview) = (displayWidth, backingScale, preview)
        isRendering = true
        renderTask = Task { [weak self] in
            do {
                let total = try await preview.frameCount(sprite: sprite)
                let image = try await preview.render(
                    recipe: recipe, sprite: sprite, index: index, width: width, backingScale: scale)
                guard let self, !Task.isCancelled else { return }
                self.image = image
                frameTotal = total
                if frameIndex >= total { frameIndex = total - 1 }
                renderError = nil
                isRendering = false
            } catch is CancellationError {
            } catch {
                self?.renderError = AppModel.message(for: error)
                self?.isRendering = false
            }
        }
    }
}

private extension EditRecipe {
    func sameEdits(as other: EditRecipe) -> Bool {
        crop == other.crop && rotationDegrees == other.rotationDegrees
            && flipHorizontal == other.flipHorizontal
            && backgroundRemoval == other.backgroundRemoval && brightness == other.brightness
            && contrast == other.contrast && saturation == other.saturation
    }
}

private extension SpriteSequence {
    func sameGrid(as other: SpriteSequence?) -> Bool {
        guard let other else { return false }
        return columns == other.columns && rows == other.rows && frameCount == other.frameCount
            && frameDurationMs == other.frameDurationMs && playbackMode == other.playbackMode
    }
}
