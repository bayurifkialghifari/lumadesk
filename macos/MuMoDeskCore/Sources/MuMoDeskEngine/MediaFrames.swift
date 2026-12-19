import CoreGraphics
import Foundation
import ImageIO
import MuMoDeskCore

public enum MediaDecodingError: Error, Equatable {
    case unreadable(String)
    case frameUnavailable(Int)
    case invalidSpriteGrid
}

/// Frames of one media file, decoded lazily and downscaled by ImageIO straight from
/// `media/<uuid>.<ext>`, so animations are never expanded into per-frame files on disk.
///
/// Not thread-safe: use each instance from one task or actor.
public final class MediaFrames {
    /// Source pixels of one frame (one cell for sprite sheets).
    public let frameSize: CGSize
    /// Per-frame duration in milliseconds, as stored in the file (not yet clamped for playback).
    public let durationsMs: [UInt64]
    public var frameCount: Int { durationsMs.count }

    private let source: CGImageSource
    /// Longest side of the whole image (the full sheet for sprites), the base of every decode size.
    private let imageLongestSide: Double
    private let sprite: SpriteSequence?
    private var sheet: (maxPixelSize: Int, image: CGImage)?

    public init(url: URL, sprite: SpriteSequence? = nil) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double
        else { throw MediaDecodingError.unreadable(url.lastPathComponent) }
        self.source = source
        self.sprite = sprite
        imageLongestSide = max(width, height)
        if let sprite {
            guard sprite.columns > 0, sprite.rows > 0,
                  sprite.frameCount > 0, sprite.frameCount <= sprite.columns * sprite.rows,
                  Double(sprite.columns) <= width, Double(sprite.rows) <= height
            else { throw MediaDecodingError.invalidSpriteGrid }
            frameSize = CGSize(
                width: (width / Double(sprite.columns)).rounded(.down),
                height: (height / Double(sprite.rows)).rounded(.down))
            durationsMs = Array(repeating: UInt64(sprite.frameDurationMs), count: Int(sprite.frameCount))
        } else {
            frameSize = CGSize(width: width, height: height)
            durationsMs = (0..<CGImageSourceGetCount(source)).map { Self.delayMs(source, at: $0) }
        }
    }

    /// Decodes frame `index` at `scale` (0 < scale ≤ 1) of its source size.
    public func frame(at index: Int, scale: CGFloat) throws -> CGImage {
        guard durationsMs.indices.contains(index) else {
            throw MediaDecodingError.frameUnavailable(index)
        }
        guard let sprite else { return try decode(index: index, scale: scale) }
        let sheetSize = Self.maxPixelSize(imageLongestSide, scale)
        if sheet?.maxPixelSize != sheetSize {
            sheet = (sheetSize, try decode(index: 0, scale: scale))
        }
        guard let image = sheet?.image else { throw MediaDecodingError.frameUnavailable(index) }
        // Cells are cut from the decoded sheet, so its real scale (after ImageIO rounding) is used.
        let actual = Double(image.width) / (frameSize.width * Double(sprite.columns))
        let column = index % Int(sprite.columns)
        let row = index / Int(sprite.columns)
        let cell = CGRect(
            x: Double(column) * frameSize.width * actual,
            y: Double(row) * frameSize.height * actual,
            width: frameSize.width * actual,
            height: frameSize.height * actual
        ).integral
        guard let frame = image.cropping(to: cell) else {
            throw MediaDecodingError.frameUnavailable(index)
        }
        return frame
    }

    private func decode(index: Int, scale: CGFloat) throws -> CGImage {
        let size = Self.maxPixelSize(imageLongestSide, scale)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            // Rotation comes from the edit recipe; EXIF orientation is ignored like v0.7.0.
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        else { throw MediaDecodingError.frameUnavailable(index) }
        return image
    }

    private static func maxPixelSize(_ longestSide: Double, _ scale: CGFloat) -> Int {
        max(1, Int(ceil(longestSide * min(max(Double(scale), 0.000_1), 1))))
    }

    /// Raw (unclamped) frame delay rounded to milliseconds, as lumadesk-core reports it.
    private static func delayMs(_ source: CGImageSource, at index: Int) -> UInt64 {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
            as? [CFString: Any] else { return 0 }
        let containers: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
        ]
        for (container, unclamped, clamped) in containers {
            if let values = properties[container] as? [CFString: Any],
               let seconds = (values[unclamped] ?? values[clamped]) as? Double {
                return UInt64(max(0, (seconds * 1000).rounded()))
            }
        }
        return 0
    }
}
