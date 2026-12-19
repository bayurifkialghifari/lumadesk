import AppKit
import Foundation
import MuMoDeskCore
import Testing

private let jelly = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("src/assets/gallery/moon-jelly.png")

/// A 320 × 240 still PNG, the kind that can be cut into sprite frames.
private func stillImage(in folder: URL) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let context = try #require(CGContext(
        data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
    let url = folder.appendingPathComponent("still.png")
    let destination = try #require(CGImageDestinationCreateWithURL(
        url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return url
}

@MainActor
private func eventually(_ condition: () throws -> Bool) async throws -> Bool {
    for _ in 0..<250 where try !condition() { try await Task.sleep(for: .milliseconds(20)) }
    return try condition()
}

@MainActor
private func openCreator(_ file: URL? = nil) async throws -> (AppModel, CreatorModel, URL) {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CreatorModelTests-\(UUID().uuidString)", isDirectory: true)
    let model = AppModel(dataRoot: root.path, legacyRoot: root.appendingPathComponent("none").path)
    await model.start()
    model.importFiles([try file ?? stillImage(in: root.appendingPathComponent("fixtures"))])
    #expect(try await eventually { model.items.count == 1 })
    let creator = try await model.creator(for: try #require(model.items.first))
    return (model, creator, root)
}

@MainActor
@Test func creatorKeepsDraftsWithinTheV070Limits() async throws {
    let (_, creator, root) = try await openCreator()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(!creator.hasChanges)
    #expect(try await eventually { creator.image != nil }, "the saved state is previewed on open")

    creator.spriteEnabled = true
    creator.columns = 100
    creator.rows = 0
    creator.spriteFrames = 999
    creator.frameDurationMs = 5
    #expect((creator.columns, creator.rows) == (64, 1))
    #expect(creator.spriteFrames == 64)
    #expect(creator.frameDurationMs == 10)
    #expect(creator.frameSize == (320 / 64, 240), "crop works in one cell")

    creator.columns = 4
    creator.rows = 2
    creator.cropEnabled = true
    #expect(creator.recipe.crop == CropRect(x: 8, y: 12, width: 64, height: 96), "a centered 80%")
    creator.setCrop(\.x, 999)
    #expect(creator.recipe.crop?.x == 79)
    #expect(creator.recipe.crop?.width == 1, "the crop stays inside the cell")
    creator.rotate(clockwise: false)
    #expect(creator.recipe.rotationDegrees == 270)
    #expect(creator.hasChanges)
    // 4 × 1 capped the frames at 4; a larger grid later does not add frames back, as in v0.7.0.
    #expect(creator.spriteFrames == 4)
    #expect(try await eventually { creator.frameTotal == 4 })
}

@MainActor
@Test func creatorChangesSaveAndReopenUnchanged() async throws {
    let (model, creator, root) = try await openCreator()
    defer { try? FileManager.default.removeItem(at: root) }
    let item = creator.item
    creator.recipe.brightness = 1.5
    creator.recipe.backgroundRemoval = .edge
    creator.spriteEnabled = true
    creator.columns = 2
    creator.rows = 2
    creator.spriteFrames = 3
    let revision = model.editsRevision
    try await model.save(creator.changes)
    #expect(model.editsRevision == revision + 1)

    let core = try MuMoDeskCore.open(dataRoot: root.path)
    let recipe = try core.editRecipe(id: item.id)
    #expect(recipe.brightness == 1.5 && recipe.backgroundRemoval == .edge)
    #expect(try core.spriteSequence(id: item.id)?.frameCount == 3)

    let reopened = try await model.creator(for: item)
    #expect(!reopened.hasChanges)
    #expect(reopened.spriteEnabled && reopened.columns == 2)
    reopened.spriteEnabled = false
    #expect(reopened.changes.clearSpriteSequence)
    try await model.save(reopened.changes)
    #expect(try core.spriteSequence(id: item.id) == nil)
}

@MainActor
@Test func animationsCannotBeCutIntoSpriteFrames() async throws {
    let (_, creator, root) = try await openCreator(jelly)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(creator.item.assetKind == .animation)
    creator.spriteEnabled = true
    #expect(!creator.spriteEnabled)
    #expect(creator.changes.spriteSequence == nil)
}
