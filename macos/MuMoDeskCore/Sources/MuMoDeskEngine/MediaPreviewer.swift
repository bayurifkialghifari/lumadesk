import CoreGraphics
import MuMoDeskCore
import QuartzCore

/// Library thumbnails drawn the way the desktop draws them: edit recipe and background removal
/// applied, sized for the space they fill.
public final class MediaPreviewer: Sendable {
    private let core: MuMoDeskCore
    private let renderer = EditRenderer()
    private let masks: MaskStore

    public init(core: MuMoDeskCore, masks: MaskStore? = nil) {
        self.core = core
        self.masks = masks ?? MaskStore(core: core)
    }

    /// Whether the engine can draw this kind; video and audio cannot be shown yet.
    public static func canDraw(_ kind: AssetKind) -> Bool {
        kind == .still || kind == .animation || kind == .spriteSheet
    }

    /// The edited first frame at `width` points.
    public func poster(mediaId: String, width: Double, backingScale: Double) async throws -> CGImage {
        let (frames, _) = try await render(mediaId, width, backingScale, only: 0)
        guard let first = frames.first else { throw MediaDecodingError.frameUnavailable(0) }
        return first
    }

    /// Every edited frame at `width` points with its playback timing, at normal speed.
    public func animation(
        mediaId: String, width: Double, backingScale: Double
    ) async throws -> ([CGImage], PlaybackSchedule) {
        try await render(mediaId, width, backingScale, only: nil)
    }

    private func render(
        _ mediaId: String, _ width: Double, _ backingScale: Double, only index: Int?
    ) async throws -> ([CGImage], PlaybackSchedule) {
        let (core, renderer, masks) = (core, renderer, masks)
        return try await Task.detached(priority: .userInitiated) {
            let source = try OverlaySource.load(core: core, mediaId: mediaId)
            return try await source.render(
                renderer: renderer, masks: masks,
                background: BackgroundMode(
                    recipe: source.recipe.backgroundRemoval, quickEdgeRemoval: false),
                width: width, speed: 1, backingScale: backingScale,
                only: index)
        }.value
    }
}

extension CALayer {
    /// Shows `frames` (`CGImage`s or `IOSurface`s) in `schedule` order as layer contents; a single
    /// frame is a still image.
    public func play<Frame: AnyObject>(frames: [Frame], schedule: PlaybackSchedule) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        removeAnimation(forKey: "frames")
        speed = 1
        timeOffset = 0
        beginTime = 0
        contents = frames.first
        if frames.count > 1 {
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = schedule.frames.map { frames[$0] }
            animation.keyTimes = schedule.keyTimes.map { NSNumber(value: $0) }
            animation.calculationMode = .discrete
            animation.duration = schedule.duration
            animation.repeatCount = schedule.repeats ? .infinity : 1
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            add(animation, forKey: "frames")
            if !schedule.repeats, let last = schedule.frames.last { contents = frames[last] }
        }
        CATransaction.commit()
    }
}
