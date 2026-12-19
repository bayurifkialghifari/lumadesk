import CoreGraphics
import Foundation
import ImageIO
import MuMoDeskCore
@testable import MuMoDeskEngine
import Testing
import UniformTypeIdentifiers

// MARK: - Fixtures

private typealias RGBA = [UInt8]
private let red: RGBA = [255, 0, 0, 255]
private let green: RGBA = [0, 255, 0, 255]
private let blue: RGBA = [0, 0, 255, 255]
private let white: RGBA = [255, 255, 255, 255]
// sRGB always exists on macOS.
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func scratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MuMoDeskEngineTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// An image whose columns are filled with `columns` colours, left to right, in equal widths.
private func stripes(_ columns: [RGBA], width: Int, height: Int) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let stripe = Double(width) / Double(columns.count)
    for (index, color) in columns.enumerated() {
        context.setFillColor(
            red: Double(color[0]) / 255, green: Double(color[1]) / 255,
            blue: Double(color[2]) / 255, alpha: Double(color[3]) / 255)
        context.fill(CGRect(x: Double(index) * stripe, y: 0, width: stripe, height: Double(height)))
    }
    return try #require(context.makeImage())
}

private func write(_ images: [CGImage], to url: URL, type: UTType, delays: [Double] = []) throws {
    let destination = try #require(CGImageDestinationCreateWithURL(
        url as CFURL, type.identifier as CFString, images.count, nil))
    for (index, image) in images.enumerated() {
        let properties: [CFString: Any] = delays.isEmpty ? [:] : [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delays[index]],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    }
    #expect(CGImageDestinationFinalize(destination))
}

/// Pixel at (`x`, `y`) with a top-left origin, as straight (unpremultiplied) RGBA.
private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> RGBA {
    var data = RGBA(repeating: 0, count: 4)
    let context = try #require(CGContext(
        data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(image, in: CGRect(
        x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    guard data[3] > 0 else { return data }
    return [0, 1, 2].map { UInt8((Double(data[$0]) * 255 / Double(data[3])).rounded()) } + [data[3]]
}

private func recipe(
    crop: CropRect? = nil, rotation: Int16 = 0, flip: Bool = false,
    brightness: Double = 1, contrast: Double = 1, saturation: Double = 1
) -> EditRecipe {
    EditRecipe(
        mediaId: UUID().uuidString.lowercased(), crop: crop, rotationDegrees: rotation,
        flipHorizontal: flip, backgroundRemoval: .none, brightness: brightness,
        contrast: contrast, saturation: saturation, updatedAt: Date())
}

private func near(_ actual: RGBA, _ expected: RGBA, tolerance: Int = 2) -> Bool {
    zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance }
}

// MARK: - Geometry

@Test func cropIsClampedLikeV070AndRotationSwapsTheEditedSize() {
    let crop = CropRect(x: 80, y: 10, width: 50, height: 30)
    #expect(EditGeometry.cropRect(crop, width: 100, height: 50)
        == CGRect(x: 80, y: 10, width: 20, height: 30))
    #expect(EditGeometry.editedSize(
        recipe: recipe(crop: crop, rotation: 90), frameSize: CGSize(width: 100, height: 50))
        == CGSize(width: 30, height: 20))
}

@Test func decodeScaleIsCropAwareAndNeverUpscales() {
    let frame = CGSize(width: 1000, height: 500)
    // 200 pt on a 2× display needs 400 px across the edited width.
    #expect(EditGeometry.decodeScale(
        recipe: recipe(), frameSize: frame, displayWidth: 200, backingScale: 2) == 0.4)
    #expect(EditGeometry.decodeScale(
        recipe: recipe(crop: CropRect(x: 0, y: 0, width: 500, height: 500)),
        frameSize: frame, displayWidth: 200, backingScale: 2) == 0.8)
    #expect(EditGeometry.decodeScale(
        recipe: recipe(crop: CropRect(x: 0, y: 0, width: 250, height: 100)),
        frameSize: frame, displayWidth: 200, backingScale: 2) == 1)
    // A quarter turn makes the crop's height the displayed width.
    #expect(EditGeometry.decodeScale(
        recipe: recipe(crop: CropRect(x: 0, y: 0, width: 800, height: 400), rotation: 90),
        frameSize: frame, displayWidth: 200, backingScale: 2) == 1)
}

// MARK: - Decoding

@Test func decodesGIFFramesAndDelaysAtTheRequestedScale() throws {
    let scratch = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let url = scratch.appendingPathComponent("two.gif")
    try write(
        [try stripes([red], width: 400, height: 200), try stripes([blue], width: 400, height: 200)],
        to: url, type: .gif, delays: [0.05, 0.12])

    let frames = try MediaFrames(url: url)
    #expect(frames.frameCount == 2)
    #expect(frames.durationsMs == [50, 120])
    #expect(frames.frameSize == CGSize(width: 400, height: 200))
    let half = try frames.frame(at: 1, scale: 0.5)
    #expect((half.width, half.height) == (200, 100))
    #expect(near(try pixel(half, 100, 50), blue))
    #expect(near(try pixel(try frames.frame(at: 0, scale: 1), 10, 10), red))
    #expect(throws: MediaDecodingError.frameUnavailable(2)) { try frames.frame(at: 2, scale: 1) }
}

@Test func cutsSpriteSheetCellsInRowMajorOrder() throws {
    let scratch = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let url = scratch.appendingPathComponent("sheet.png")
    // 2 × 2 grid of 50 px cells: top row red | green, bottom row blue | white.
    let context = try #require(CGContext(
        data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for (color, rect) in [
        (red, CGRect(x: 0, y: 50, width: 50, height: 50)),
        (green, CGRect(x: 50, y: 50, width: 50, height: 50)),
        (blue, CGRect(x: 0, y: 0, width: 50, height: 50)),
        (white, CGRect(x: 50, y: 0, width: 50, height: 50)),
    ] {
        context.setFillColor(
            red: Double(color[0]) / 255, green: Double(color[1]) / 255,
            blue: Double(color[2]) / 255, alpha: 1)
        context.fill(rect)
    }
    try write([try #require(context.makeImage())], to: url, type: .png)
    let sprite = SpriteSequence(
        mediaId: UUID().uuidString.lowercased(), columns: 2, rows: 2, frameCount: 3,
        frameDurationMs: 80, playbackMode: .loop, updatedAt: Date())

    let frames = try MediaFrames(url: url, sprite: sprite)
    #expect(frames.durationsMs == [80, 80, 80])
    #expect(frames.frameSize == CGSize(width: 50, height: 50))
    for (index, expected) in [red, green, blue].enumerated() {
        let cell = try frames.frame(at: index, scale: 0.5)
        #expect((cell.width, cell.height) == (25, 25))
        #expect(near(try pixel(cell, 12, 12), expected), "cell \(index)")
    }
}

/// The Swift decoder must agree with lumadesk-core on every bundled Gallery asset.
@Test(arguments: ["neon-orbit.webp", "pixel-bloom.gif", "moon-jelly.png", "signal-ghost.webp"])
func agreesWithTheRustCoreOnGalleryAssets(name: String) throws {
    let scratch = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let asset = repoRoot.appendingPathComponent("src/assets/gallery/\(name)")
    let core = try MuMoDeskCore.open(dataRoot: scratch.path)
    guard case let .imported(item) = try core.importFile(path: asset.path) else {
        Issue.record("\(name) must import")
        return
    }

    let frames = try MediaFrames(url: URL(fileURLWithPath: try core.managedMediaPath(id: item.id)))
    #expect(frames.frameCount == Int(item.frameCount))
    #expect(frames.durationsMs.reduce(0, +) == item.durationMs)
    #expect(frames.frameSize == CGSize(width: Double(item.width), height: Double(item.height)))
    _ = try frames.frame(at: frames.frameCount - 1, scale: 0.25)
}

// MARK: - Editing

@Test func cropsFlipsAndRotatesLikeTheCanvasRenderer() throws {
    let renderer = EditRenderer()
    let frame = try stripes([red, red, green, green], width: 4, height: 2)
    let size = CGSize(width: 4, height: 2)

    let cropped = try renderer.render(
        frame: frame, frameSize: size,
        recipe: recipe(crop: CropRect(x: 2, y: 0, width: 2, height: 2)))
    #expect((cropped.width, cropped.height) == (2, 2))
    #expect(near(try pixel(cropped, 0, 0), green))

    let flipped = try renderer.render(frame: frame, frameSize: size, recipe: recipe(flip: true))
    #expect(near(try pixel(flipped, 0, 0), green))
    #expect(near(try pixel(flipped, 3, 1), red))

    // Clockwise: the left (red) half ends up on top.
    let rotated = try renderer.render(frame: frame, frameSize: size, recipe: recipe(rotation: 90))
    #expect((rotated.width, rotated.height) == (2, 4))
    #expect(near(try pixel(rotated, 0, 0), red))
    #expect(near(try pixel(rotated, 1, 3), green))

    let upsideDown = try renderer.render(frame: frame, frameSize: size, recipe: recipe(rotation: 180))
    #expect(near(try pixel(upsideDown, 0, 0), green))
}

@Test func cropUsesSourcePixelsEvenWhenTheFrameWasDecodedSmaller() throws {
    let renderer = EditRenderer()
    let decodedAtHalf = try stripes([red, green], width: 50, height: 10)
    let edited = try renderer.render(
        frame: decodedAtHalf, frameSize: CGSize(width: 100, height: 20),
        recipe: recipe(crop: CropRect(x: 50, y: 0, width: 50, height: 20)))
    #expect((edited.width, edited.height) == (25, 10))
    #expect(near(try pixel(edited, 0, 0), green))

    // Odd widths turned a quarter keep whole pixels (no resampled border).
    let turned = try renderer.render(
        frame: decodedAtHalf, frameSize: CGSize(width: 100, height: 20),
        recipe: recipe(crop: CropRect(x: 50, y: 0, width: 50, height: 20), rotation: 270))
    #expect((turned.width, turned.height) == (10, 25))
    #expect(near(try pixel(turned, 9, 24), green))
}

@Test func colourControlsFollowTheCSSFilterFormulas() throws {
    let renderer = EditRenderer()
    let frame = try stripes([red], width: 2, height: 2)
    let size = CGSize(width: 2, height: 2)
    func render(_ edit: EditRecipe) throws -> RGBA {
        try pixel(try renderer.render(frame: frame, frameSize: size, recipe: edit), 0, 0)
    }

    #expect(near(try render(recipe(brightness: 0)), [0, 0, 0, 255]))
    #expect(near(try render(recipe(brightness: 0.5)), [128, 0, 0, 255]))
    #expect(near(try render(recipe(contrast: 0)), [128, 128, 128, 255]))
    // CSS saturate(0) on pure red leaves Rec. 709 luma: 0.2126 × 255 ≈ 54.
    #expect(near(try render(recipe(saturation: 0)), [54, 54, 54, 255]))
    #expect(near(try render(recipe(brightness: 2)), red))
}

@Test func maskClearsBackgroundBeforeCropping() throws {
    let renderer = EditRenderer()
    let frame = try stripes([red, green], width: 4, height: 2)
    let mask = try stripes([[0, 0, 0, 255], white], width: 2, height: 1)
    let edited = try renderer.render(
        frame: frame, frameSize: CGSize(width: 4, height: 2), recipe: recipe(), mask: mask)
    #expect(try pixel(edited, 0, 0)[3] == 0)
    #expect(near(try pixel(edited, 3, 1), green))
}

// MARK: - Creator preview

private func sprite(_ id: String, columns: UInt32, rows: UInt32 = 1, frames: UInt32) -> SpriteSequence {
    SpriteSequence(
        mediaId: id, columns: columns, rows: rows, frameCount: frames, frameDurationMs: 100,
        playbackMode: .loop, updatedAt: Date())
}

@Test func creatorPreviewDrawsDraftRecipesAndSpriteGrids() async throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sheet = directory.appendingPathComponent("sheet.png")
    try write([try stripes([red, green, blue, white], width: 40, height: 10)], to: sheet, type: .png)
    let core = try MuMoDeskCore.open(dataRoot: directory.appendingPathComponent("library").path)
    guard case let .imported(item) = try core.importFile(path: sheet.path) else {
        Issue.record("import failed"); return
    }
    let preview = try CreatorPreview(core: core, mediaId: item.id)
    let grid = sprite(item.id, columns: 4, frames: 4)
    #expect(try await preview.frameCount(sprite: nil) == 1)
    #expect(try await preview.frameCount(sprite: grid) == 4)

    let third = try await preview.render(
        recipe: recipe(), sprite: grid, index: 2, width: 10, backingScale: 1)
    #expect((third.width, third.height) == (10, 10))
    #expect(near(try pixel(third, 5, 5), blue))

    let turned = try await preview.render(
        recipe: recipe(rotation: 90), sprite: nil, index: 0, width: 40, backingScale: 1)
    #expect((turned.width, turned.height) == (10, 40), "the draft recipe, not the saved one")
    let dark = try await preview.render(
        recipe: recipe(brightness: 0), sprite: grid, index: 9, width: 10, backingScale: 1)
    #expect(near(try pixel(dark, 5, 5), [0, 0, 0, 255]), "an index past the end shows the last frame")
    #expect(try core.editRecipe(id: item.id).rotationDegrees == 0, "previews save nothing")
}
