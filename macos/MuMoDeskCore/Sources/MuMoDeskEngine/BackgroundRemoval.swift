import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import MuMoDeskCore
import UniformTypeIdentifiers
import Vision

/// How an overlay's background is removed, resolved with v0.7.0 precedence.
public enum BackgroundMode: Equatable, Hashable, Sendable {
    case none
    /// Clears the background colour connected to the frame edges (v0.7.0 quick edge removal).
    case edge
    /// Apple Vision foreground mask; `quality` masks full-resolution frames.
    case ai(quality: Bool)

    /// The recipe's AI choice wins, then the recipe's or the overlay's edge removal.
    public init(recipe: BackgroundRemovalMode, quickEdgeRemoval: Bool) {
        switch recipe {
        case .aiFast: self = .ai(quality: false)
        case .aiQuality: self = .ai(quality: true)
        case .edge: self = .edge
        case .none: self = quickEdgeRemoval ? .edge : .none
        }
    }
}

// MARK: - Edge removal

/// Port of v0.7.0's `removeEdgeConnectedBackground`: the dominant border colour (512-bucket
/// histogram) is flood-filled from the edges, fully cleared within distance 28 and feathered up
/// to 72. Returns a greyscale mask (white keeps), or `nil` when the frame has no opaque border.
public enum EdgeMask {
    static let transparentDistance = 28.0
    static let backgroundDistance = 72.0

    public static func make(for image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Canvas getImageData gives straight colour, so unpremultiply before measuring.
        func color(_ index: Int) -> (Double, Double, Double, UInt8) {
            let offset = index * 4
            let alpha = pixels[offset + 3]
            guard alpha > 0 else { return (0, 0, 0, 0) }
            let scale = 255 / Double(alpha)
            return (
                min(255, (Double(pixels[offset]) * scale).rounded()),
                min(255, (Double(pixels[offset + 1]) * scale).rounded()),
                min(255, (Double(pixels[offset + 2]) * scale).rounded()), alpha)
        }
        let border = borderIndices(width: width, height: height)

        var counts = [Int](repeating: 0, count: 512)
        var sums = [(Double, Double, Double)](repeating: (0, 0, 0), count: 512)
        for index in border {
            let (red, green, blue, alpha) = color(index)
            guard alpha > 0 else { continue }
            let bucket = (Int(red) >> 5) * 64 + (Int(green) >> 5) * 8 + (Int(blue) >> 5)
            counts[bucket] += 1
            sums[bucket].0 += red
            sums[bucket].1 += green
            sums[bucket].2 += blue
        }
        guard let dominant = counts.indices.max(by: { counts[$0] < counts[$1] }),
              counts[dominant] > 0 else { return nil }
        let count = Double(counts[dominant])
        let background = (
            (sums[dominant].0 / count).rounded(), (sums[dominant].1 / count).rounded(),
            (sums[dominant].2 / count).rounded())

        var mask = [UInt8](repeating: 255, count: width * height)
        var visited = [Bool](repeating: false, count: width * height)
        var queue = [Int]()
        queue.reserveCapacity(width * height)
        func enqueue(_ index: Int) {
            guard !visited[index] else { return }
            visited[index] = true
            let (red, green, blue, alpha) = color(index)
            if alpha == 0 {
                queue.append(index)
                return
            }
            let distance = ((red - background.0) * (red - background.0)
                + (green - background.1) * (green - background.1)
                + (blue - background.2) * (blue - background.2)).squareRoot()
            guard distance <= backgroundDistance else { return }
            let feather = min(1, max(0, (distance - transparentDistance)
                / (backgroundDistance - transparentDistance)))
            mask[index] = UInt8((255 * feather).rounded())
            queue.append(index)
        }
        border.forEach(enqueue)
        var head = 0
        while head < queue.count {
            let index = queue[head]
            head += 1
            let x = index % width
            if x > 0 { enqueue(index - 1) }
            if x + 1 < width { enqueue(index + 1) }
            if index >= width { enqueue(index - width) }
            if index + width < width * height { enqueue(index + width) }
        }
        return greyImage(mask, width: width, height: height)
    }

    /// Top and bottom rows, then the left and right columns between them, like v0.7.0.
    private static func borderIndices(width: Int, height: Int) -> [Int] {
        var indices = [Int]()
        for x in 0..<width {
            indices.append(x)
            if height > 1 { indices.append((height - 1) * width + x) }
        }
        if height > 2 {
            for y in 1..<(height - 1) {
                indices.append(y * width)
                if width > 1 { indices.append(y * width + width - 1) }
            }
        }
        return indices
    }
}

func greyImage(_ values: [UInt8], width: Int, height: Int) -> CGImage? {
    guard let provider = CGDataProvider(data: Data(values) as CFData) else { return nil }
    return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

// MARK: - Vision masks

/// Generates, caches, and reuses Apple Vision foreground masks.
///
/// Masks live where v0.7.0 put them, `masks/<fast|quality>/<media>/<source key>/<index>.png`,
/// written atomically and registered as segmentation-mask variants, so the core's cache trimming
/// and clearing manage them. The actor runs one request at a time: an overlay asking for a mask
/// another overlay is already making waits and then reads the finished file (single flight).
public actor MaskStore {
    /// Longest side of the frame a fast mask is computed from.
    static let fastMaskMaxPixelSize = 512.0

    private let core: MuMoDeskCore
    private let context = CIContext(options: [.workingColorSpace: NSNull()])
    /// One decoder per file and sprite grid: the same file cut into another grid has other frames.
    private var media: [String: MediaFrames] = [:]

    public init(core: MuMoDeskCore) {
        self.core = core
    }

    /// The mask for frame `index`, or `nil` when Vision finds no foreground.
    func mask(for source: OverlaySource, index: Int, quality: Bool) throws -> CGImage? {
        let relative = Self.relativePath(source: source, index: index, quality: quality)
        let url = source.dataRoot.appendingPathComponent(relative)
        if let cached = Self.load(url) { return cached }

        let decoderKey = url.deletingLastPathComponent().path
        let frames = try media[decoderKey] ?? MediaFrames(url: source.url, sprite: source.sprite)
        media[decoderKey] = frames
        let longest = max(frames.frameSize.width, frames.frameSize.height)
        let scale = quality ? 1 : min(1, Self.fastMaskMaxPixelSize / max(longest, 1))
        let frame = try frames.frame(at: index, scale: scale)
        guard let mask = try foregroundMask(frame) else { return nil }
        try Self.writeAtomically(mask, to: url)
        _ = try core.upsertMediaVariant(
            id: source.mediaId, kind: .segmentationMask, relativePath: relative,
            width: UInt32(mask.width), height: UInt32(mask.height))
        return mask
    }

    private func foregroundMask(_ image: CGImage) throws -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
        let buffer = try result.generateScaledMaskForImage(
            forInstances: result.allInstances, from: handler)
        let mask = CIImage(cvPixelBuffer: buffer)
        return context.createCGImage(
            mask, from: mask.extent, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
    }

    /// Same layout and source key as v0.7.0 (`src-tauri/src/ai.rs`).
    static func relativePath(source: OverlaySource, index: Int, quality: Bool) -> String {
        let key = sourceKey(contentHash: source.contentHash, sprite: source.sprite)
        let name = String(format: "%08d.png", index)
        return "masks/\(quality ? "quality" : "fast")/\(source.mediaId)/\(key)/\(name)"
    }

    static func sourceKey(contentHash: String, sprite: SpriteSequence?) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(contentHash.utf8))
        if let sprite {
            for value in [sprite.columns, sprite.rows, sprite.frameCount, sprite.frameDurationMs] {
                withUnsafeBytes(of: value.littleEndian) { hasher.update(bufferPointer: $0) }
            }
            let mode = switch sprite.playbackMode {
            case .loop: "loop"
            case .once: "once"
            case .pingPong: "ping_pong"
            }
            hasher.update(data: Data(mode.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func writeAtomically(_ image: CGImage, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".mask-\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(
            temporary as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        // rename(2) replaces atomically, so a reader never sees a half-written mask.
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
