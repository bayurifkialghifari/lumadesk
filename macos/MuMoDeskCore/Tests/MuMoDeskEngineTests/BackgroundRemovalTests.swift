import AppKit
import Foundation
import MuMoDeskCore
@testable import MuMoDeskEngine
import Testing

private let galleryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("src/assets/gallery")

private func library() throws -> (MuMoDeskCore, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("BackgroundRemovalTests-\(UUID().uuidString)", isDirectory: true)
    return (try MuMoDeskCore.open(dataRoot: root.path), root)
}

private func importAsset(_ name: String, into core: MuMoDeskCore) throws -> MediaItem {
    switch try core.importFile(path: galleryRoot.appendingPathComponent(name).path) {
    case let .imported(item), let .duplicate(item): item
    }
}

/// Grey value of a mask pixel, top-left origin.
private func grey(_ image: CGImage, _ x: Int, _ y: Int) throws -> UInt8 {
    var value: UInt8 = 0
    let context = try #require(CGContext(
        data: &value, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.draw(image, in: CGRect(
        x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    return value
}

/// White canvas with a red ring; the ring's inside is white too but not connected to the edge.
private func ringImage() throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 30, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 30, height: 30))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 5, y: 5, width: 20, height: 20))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 10, y: 10, width: 10, height: 10))
    return try #require(context.makeImage())
}

@Test func backgroundModeFollowsV070Precedence() {
    #expect(BackgroundMode(recipe: .aiQuality, quickEdgeRemoval: true) == .ai(quality: true))
    #expect(BackgroundMode(recipe: .aiFast, quickEdgeRemoval: false) == .ai(quality: false))
    #expect(BackgroundMode(recipe: .edge, quickEdgeRemoval: false) == .edge)
    #expect(BackgroundMode(recipe: .none, quickEdgeRemoval: true) == .edge)
    #expect(BackgroundMode(recipe: .none, quickEdgeRemoval: false) == .none)
}

@Test func edgeMaskClearsOnlyTheEdgeConnectedBackground() throws {
    let mask = try #require(EdgeMask.make(for: try ringImage()))
    #expect(try grey(mask, 0, 0) == 0)
    #expect(try grey(mask, 29, 29) == 0)
    #expect(try grey(mask, 7, 7) == 255, "the red ring stays")
    #expect(try grey(mask, 15, 15) == 255, "white enclosed by the ring is not background")
}

@Test func edgeMaskSkipsFramesWithoutAnOpaqueBorder() throws {
    let context = try #require(CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    #expect(EdgeMask.make(for: try #require(context.makeImage())) == nil)
}

/// Vectors computed independently from the Rust formula in `src-tauri/src/ai.rs`.
@Test func sourceKeysMatchTheRustFormula() {
    let hash = "9b9fb55565335a619f451148810919030bffe230b4d3eb7a69cfe4e5039bd9a4"
    #expect(MaskStore.sourceKey(contentHash: hash, sprite: nil)
        == "dda4676aa75b861c6f6ad09737531ee3aaf80d7094a4b9bb2fbc7627ca70b4e2")
    let sprite = SpriteSequence(
        mediaId: UUID().uuidString.lowercased(), columns: 4, rows: 2, frameCount: 7,
        frameDurationMs: 80, playbackMode: .pingPong, updatedAt: Date())
    #expect(MaskStore.sourceKey(contentHash: hash, sprite: sprite)
        == "134c956b56419c03aa25667ac0806d245f3df24da82655256707007d8ce2d5b8")
}

@Test func visionMasksAreCachedRegisteredAndClearedByTheCore() async throws {
    let (core, root) = try library()
    defer { try? FileManager.default.removeItem(at: root) }
    let item = try importAsset("moon-jelly.png", into: core)
    let source = try OverlaySource.load(core: core, mediaId: item.id)
    let store = MaskStore(core: core)

    let mask = try #require(try await store.mask(for: source, index: 0, quality: false))
    #expect((mask.width, mask.height) == (Int(item.width), Int(item.height)))
    let relative = MaskStore.relativePath(source: source, index: 0, quality: false)
    #expect(relative.hasPrefix("masks/fast/\(item.id)/"))
    let file = root.appendingPathComponent(relative)
    let written = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
    #expect(try core.mediaVariants(id: item.id).map(\.relativePath) == [relative])
    let leftovers = try FileManager.default.contentsOfDirectory(
        atPath: file.deletingLastPathComponent().path).filter { $0.hasSuffix(".part") }
    #expect(leftovers.isEmpty)

    _ = try await store.mask(for: source, index: 0, quality: false)
    let reread = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
    #expect(reread as? Date == written as? Date, "the second request reads the cached file")

    try core.clearGeneratedCache()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try core.mediaVariants(id: item.id).isEmpty)
}

@MainActor
@Test func overlaysWithAIRemovalShareOneMaskPerFrame() async throws {
    _ = NSApplication.shared
    let (core, root) = try library()
    defer { try? FileManager.default.removeItem(at: root) }
    let item = try importAsset("pixel-bloom.gif", into: core)
    _ = try core.updateEditRecipe(id: item.id, patch: EditRecipePatch(
        crop: nil, rotationDegrees: nil, flipHorizontal: nil, backgroundRemoval: .aiFast,
        brightness: nil, contrast: nil, saturation: nil))
    for x in [80.0, 420.0] {
        _ = try core.createOverlay(input: NewOverlay(mediaId: item.id, monitorId: nil, x: x, y: 200))
    }

    let controller = OverlayController(core: core)
    await controller.sync()
    await controller.waitForRendering()

    // Frames where Vision finds no foreground fall back to edge removal and store no mask.
    let variants = try core.mediaVariants(id: item.id)
    #expect(variants.count > Int(item.frameCount) / 2)
    #expect(variants.count <= Int(item.frameCount))
    #expect(Set(variants.map(\.relativePath)).count == variants.count, "one mask per frame")
    for id in controller.overlayIDs {
        let panel = try #require(controller.panel(for: id))
        let animation = panel.contentLayer.animation(forKey: "frames") as? CAKeyframeAnimation
        #expect(animation?.values?.count == Int(item.frameCount))
    }
    let masks = root.appendingPathComponent("masks/fast/\(item.id)")
    let files = try FileManager.default.subpathsOfDirectory(atPath: masks.path)
    #expect(files.filter { $0.hasSuffix(".png") }.count == variants.count)
    #expect(!files.contains { $0.hasSuffix(".part") })
}

/// Masks for one file cut into two grids come from each grid's own frames.
@Test func masksFollowTheSpriteGridTheyAreAskedFor() async throws {
    let (core, root) = try library()
    defer { try? FileManager.default.removeItem(at: root) }
    let jelly = try #require(CGImageSourceCreateWithURL(
        galleryRoot.appendingPathComponent("moon-jelly.png") as CFURL, nil)
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    let context = try #require(CGContext(
        data: nil, width: jelly.width * 2, height: jelly.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: jelly.width * 2, height: jelly.height))
    context.draw(jelly, in: CGRect(x: 0, y: 0, width: jelly.width, height: jelly.height))
    let sheetURL = root.appendingPathComponent("sheet.png")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let destination = try #require(CGImageDestinationCreateWithURL(
        sheetURL as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    guard case let .imported(item) = try core.importFile(path: sheetURL.path) else {
        Issue.record("import failed"); return
    }

    let saved = try OverlaySource.load(core: core, mediaId: item.id)
    func cut(_ columns: UInt32) -> OverlaySource {
        OverlaySource(
            mediaId: saved.mediaId, contentHash: saved.contentHash, url: saved.url,
            recipe: saved.recipe,
            sprite: SpriteSequence(
                mediaId: item.id, columns: columns, rows: 1, frameCount: 1, frameDurationMs: 100,
                playbackMode: .loop, updatedAt: Date()),
            imageSize: saved.imageSize)
    }
    let store = MaskStore(core: core)
    let half = try #require(try await store.mask(for: cut(2), index: 0, quality: false))
    let whole = try #require(try await store.mask(for: cut(1), index: 0, quality: false))
    #expect(half.width == jelly.width)
    #expect(whole.width == min(jelly.width * 2, Int(MaskStore.fastMaskMaxPixelSize)))
}
