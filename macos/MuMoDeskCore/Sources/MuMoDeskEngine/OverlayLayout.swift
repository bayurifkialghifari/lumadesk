import CoreGraphics
import MuMoDeskCore

/// Overlay geometry, matching LumaDesk v0.7.0.
///
/// Stored positions are global logical points with a top-left origin on the primary display (the
/// Tauri convention). AppKit frames use a bottom-left origin, so every conversion goes through
/// the primary display's height.
public enum OverlayLayout {
    public static let maxDimension: Double = 4096
    public static let duplicateOffset: Double = 24

    /// Window size for an overlay `width` points wide showing content of `contentSize`.
    public static func size(width: Double, contentSize: CGSize) -> CGSize {
        let width = min(max(width, 1), maxDimension)
        let height = width * contentSize.height / max(contentSize.width, 1)
        if height <= maxDimension {
            return CGSize(width: width, height: max(height, 1))
        }
        return CGSize(width: max(width * maxDimension / height, 1), height: maxDimension)
    }

    /// AppKit frame for a stored top-left position.
    public static func frame(x: Double, y: Double, size: CGSize, primaryHeight: Double) -> CGRect {
        CGRect(x: x, y: primaryHeight - y - size.height, width: size.width, height: size.height)
    }

    /// Stored top-left position for an AppKit frame.
    public static func position(of frame: CGRect, primaryHeight: Double) -> CGPoint {
        CGPoint(x: frame.minX, y: primaryHeight - frame.maxY)
    }
}

/// Frame order and timing for one overlay, matching the v0.7.0 player.
public struct PlaybackSchedule: Equatable, Sendable {
    public static let minimumFrameDelayMs: Double = 16

    /// Frame indices in play order for one cycle.
    public let frames: [Int]
    /// Start of each entry in `frames` as a fraction of `duration`, then 1. A discrete keyframe
    /// animation needs that closing entry: without it Core Animation never shows the last frame.
    public let keyTimes: [Double]
    /// One cycle, in seconds.
    public let duration: Double
    /// `false` for sprite sequences set to play once: the last frame then stays.
    public let repeats: Bool

    public init(durationsMs: [UInt64], speed: Double, mode: SpritePlaybackMode) {
        let count = durationsMs.count
        var order = Array(0..<count)
        // Ping-pong turns at both ends without showing the end frames twice: 0…n-1…1.
        if mode == .pingPong, count > 2 {
            order += (1..<(count - 1)).reversed()
        }
        let delays = order.map { index in
            max(Self.minimumFrameDelayMs, (Double(durationsMs[index]) / max(speed, 0.01)).rounded())
        }
        let total = delays.reduce(0, +)
        var start = 0.0
        keyTimes = delays.map { delay in
            defer { start += delay }
            return total > 0 ? start / total : 0
        } + [1]
        frames = order
        duration = total / 1000
        repeats = mode != .once
    }
}

/// Keeps one overlay's decoded frames within a memory budget.
public enum FrameBudget {
    /// Per-overlay budget for fully decoded frames.
    public static let bytes: Double = 64 * 1024 * 1024

    /// Decode scale lowered, if needed, so `frameCount` frames of `editedSize` (source pixels) at
    /// `scale` fit in `bytes`.
    // shortcut: very long animations are downscaled to fit instead of streamed frame by frame;
    // stream from MediaFrames on a timer if such overlays look too soft.
    public static func scale(_ scale: CGFloat, editedSize: CGSize, frameCount: Int) -> CGFloat {
        let needed = Double(frameCount) * editedSize.width * editedSize.height * 4 * scale * scale
        guard needed > bytes else { return scale }
        return scale * (bytes / needed).squareRoot()
    }
}
