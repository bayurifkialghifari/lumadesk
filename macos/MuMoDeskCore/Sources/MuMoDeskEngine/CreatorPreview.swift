import CoreGraphics
import Foundation
import MuMoDeskCore

/// Creator Studio's live preview: one frame drawn with a draft recipe and sprite grid that are
/// not saved yet. Decoded frames and masks are kept, so moving a slider only re-runs Core Image.
public actor CreatorPreview {
    private let saved: OverlaySource
    private let renderer = EditRenderer()
    private let masks: MaskStore
    private var decoder: (grid: SpriteGrid?, frames: MediaFrames)?
    private var decoded: (key: FrameKey, frame: CGImage)?
    private var mask: (key: MaskKey, image: CGImage?)?

    private struct SpriteGrid: Equatable { let columns, rows, frameCount: UInt32 }
    private struct FrameKey: Equatable { let grid: SpriteGrid?, index: Int, scale: CGFloat }
    private struct MaskKey: Equatable { let frame: FrameKey, mode: BackgroundMode }

    /// Reads the item from the library; call it off the main thread.
    public init(core: MuMoDeskCore, mediaId: String, masks: MaskStore? = nil) throws {
        saved = try OverlaySource.load(core: core, mediaId: mediaId)
        self.masks = masks ?? MaskStore(core: core)
    }

    /// Frames the item has when cut into `sprite`, or as it is without one.
    public func frameCount(sprite: SpriteSequence?) throws -> Int {
        try frames(for: sprite).frameCount
    }

    /// Frame `index` (clamped to the frames there are) with `recipe`, fitted to `width` points.
    public func render(
        recipe: EditRecipe, sprite: SpriteSequence?, index: Int, width: Double, backingScale: Double
    ) async throws -> CGImage {
        let draft = OverlaySource(
            mediaId: saved.mediaId, contentHash: saved.contentHash, url: saved.url, recipe: recipe,
            sprite: sprite, imageSize: saved.imageSize)
        let media = try frames(for: sprite)
        let index = min(max(index, 0), media.frameCount - 1)
        let scale = EditGeometry.decodeScale(
            recipe: recipe, frameSize: media.frameSize, displayWidth: width, backingScale: backingScale)
        let frameKey = FrameKey(grid: Self.grid(sprite), index: index, scale: scale)
        let frame: CGImage
        if let decoded, decoded.key == frameKey {
            frame = decoded.frame
        } else {
            frame = try media.frame(at: index, scale: scale)
            decoded = (frameKey, frame)
        }
        let mode = BackgroundMode(recipe: recipe.backgroundRemoval, quickEdgeRemoval: false)
        let maskKey = MaskKey(frame: frameKey, mode: mode)
        let maskImage: CGImage?
        if let mask, mask.key == maskKey {
            maskImage = mask.image
        } else {
            maskImage = await draft.mask(for: frame, index: index, background: mode, masks: masks)
            mask = (maskKey, maskImage)
        }
        try Task.checkCancellation()
        return try renderer.render(
            frame: frame, frameSize: media.frameSize, recipe: recipe, mask: maskImage)
    }

    private func frames(for sprite: SpriteSequence?) throws -> MediaFrames {
        let grid = Self.grid(sprite)
        if let decoder, decoder.grid == grid { return decoder.frames }
        let frames = try MediaFrames(url: saved.url, sprite: sprite)
        decoder = (grid, frames)
        decoded = nil
        return frames
    }

    private static func grid(_ sprite: SpriteSequence?) -> SpriteGrid? {
        sprite.map { SpriteGrid(columns: $0.columns, rows: $0.rows, frameCount: $0.frameCount) }
    }
}
