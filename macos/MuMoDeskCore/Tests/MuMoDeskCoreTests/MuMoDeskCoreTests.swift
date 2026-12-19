import CoreGraphics
import Foundation
import ImageIO
import MuMoDeskCore
import Testing
import UniformTypeIdentifiers

/// Set to a LumaDesk v0.7.0 data folder to run the compatibility test against a copy of it.
private let legacyDataKey = "MUMODESK_V070_DATA"

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MuMoDeskCoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Writes a solid-colour PNG, so every call produces new content (and a new content hash).
private func writePNG(to url: URL, width: Int = 8, height: Int = 6) throws {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: 0.5, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let destination = try #require(
        CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
}

private let allMedia = LibraryQuery(
    search: nil, assetKind: nil, mediaFormat: nil, favoriteOnly: false, tag: nil, limit: nil,
    offset: 0)

private func moveOverlay(x: Double, y: Double) -> OverlayPatch {
    OverlayPatch(
        monitorId: nil, x: x, y: y, width: nil, opacity: nil, speed: nil, flipHorizontal: nil,
        removeBackground: nil, clickThrough: nil, isPlaying: nil, zOrder: nil, isActive: nil)
}

private func importNewPNG(into core: MuMoDeskCore, scratch: URL) throws -> MediaItem {
    let source = scratch.appendingPathComponent("sticker-\(UUID().uuidString).png")
    try writePNG(to: source)
    guard case let .imported(item) = try core.importFile(path: source.path) else {
        Issue.record("A freshly generated PNG must import as new media")
        throw CocoaError(.fileWriteUnknown)
    }
    return item
}

@Test func importsAndPersistsOverlayPositionAcrossReopen() throws {
    let scratch = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let data = scratch.appendingPathComponent("data").path

    let core = try MuMoDeskCore.open(dataRoot: data)
    let item = try importNewPNG(into: core, scratch: scratch)
    let overlay = try core.createOverlay(
        input: NewOverlay(mediaId: item.id, monitorId: nil, x: 10, y: 20))
    _ = try core.updateOverlay(id: overlay.id, patch: moveOverlay(x: 640.5, y: -12))
    #expect(FileManager.default.fileExists(atPath: try core.thumbnailPath(id: item.id)))

    let reopened = try MuMoDeskCore.open(dataRoot: data)
    let page = try reopened.listMedia(query: allMedia)
    #expect(page.total == 1)
    #expect(page.items.first?.id == item.id)
    #expect(page.items.first?.createdAt.timeIntervalSinceNow ?? -.infinity > -60)
    let restored = try reopened.overlay(id: overlay.id)
    #expect(restored.x == 640.5)
    #expect(restored.y == -12)
}

@Test func coreErrorsArriveAsTypedSwiftErrors() throws {
    let scratch = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let core = try MuMoDeskCore.open(dataRoot: scratch.path)

    do {
        _ = try core.mediaItem(id: UUID().uuidString.lowercased())
        Issue.record("A missing media item must throw")
    } catch let MuMoDeskError.Core(code, message, _) {
        #expect(code == .notFound)
        #expect(message.hasSuffix("was not found."))
    }
}

/// Opens a copy of a real v0.7.0 data folder; the original is only read, never opened by SQLite.
@Test(.enabled(if: ProcessInfo.processInfo.environment[legacyDataKey] != nil))
func opensACopyOfLumaDeskV070Data() throws {
    let original = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment[legacyDataKey]))
    let originalDatabase = original.appendingPathComponent("lumadesk.sqlite3")
    let fileManager = FileManager.default
    let before = try fileManager.attributesOfItem(atPath: originalDatabase.path)

    let scratch = try temporaryDirectory()
    defer { try? fileManager.removeItem(at: scratch) }
    let copy = scratch.appendingPathComponent("data")
    try fileManager.createDirectory(at: copy, withIntermediateDirectories: true)
    // AI models can be hundreds of MB and are not needed to read the library.
    for name in try fileManager.contentsOfDirectory(atPath: original.path) where name != "models" {
        try fileManager.copyItem(
            at: original.appendingPathComponent(name), to: copy.appendingPathComponent(name))
    }

    let core = try MuMoDeskCore.open(dataRoot: copy.path)
    let legacy = try core.listMedia(query: allMedia)
    #expect(legacy.total > 0)
    for item in legacy.items {
        #expect(fileManager.fileExists(atPath: try core.managedMediaPath(id: item.id)))
    }
    _ = try core.getSettings()
    _ = try core.listDesktopScenes()

    let added = try importNewPNG(into: core, scratch: scratch)
    #expect(try core.listMedia(query: allMedia).total == legacy.total + 1)
    let overlay = try core.listOverlays().first
        ?? core.createOverlay(input: NewOverlay(mediaId: added.id, monitorId: nil, x: 0, y: 0))
    _ = try core.updateOverlay(id: overlay.id, patch: moveOverlay(x: 123.25, y: 456.75))

    let reopened = try MuMoDeskCore.open(dataRoot: copy.path)
    let moved = try reopened.overlay(id: overlay.id)
    #expect(moved.x == 123.25)
    #expect(moved.y == 456.75)

    let after = try fileManager.attributesOfItem(atPath: originalDatabase.path)
    #expect(after[.modificationDate] as? Date == before[.modificationDate] as? Date)
    #expect(after[.size] as? Int == before[.size] as? Int)
}

/// Migrates a copy of a real v0.7.0 data folder into a fresh MuMoDesk folder.
@Test(.enabled(if: ProcessInfo.processInfo.environment[legacyDataKey] != nil))
func migratesACopyOfLumaDeskV070Data() throws {
    let fileManager = FileManager.default
    let original = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment[legacyDataKey]))
    let scratch = try temporaryDirectory()
    defer { try? fileManager.removeItem(at: scratch) }
    let legacy = scratch.appendingPathComponent("app.lumadesk.desktop")
    try fileManager.createDirectory(at: legacy, withIntermediateDirectories: true)
    for name in try fileManager.contentsOfDirectory(atPath: original.path) where name != "models" {
        try fileManager.copyItem(
            at: original.appendingPathComponent(name), to: legacy.appendingPathComponent(name))
    }
    let expected = try MuMoDeskCore.open(dataRoot: legacy.path)
    let expectedMedia = try expected.listMedia(query: allMedia)
    let expectedOverlays = try expected.listOverlays()
    let data = scratch.appendingPathComponent("app.mumodesk.desktop")

    #expect(try migrateLegacyData(legacyRoot: legacy.path, dataRoot: data.path))
    #expect(try !migrateLegacyData(legacyRoot: legacy.path, dataRoot: data.path))

    let core = try MuMoDeskCore.open(dataRoot: data.path)
    let media = try core.listMedia(query: allMedia)
    #expect(media.items.map(\.id) == expectedMedia.items.map(\.id))
    for item in media.items {
        #expect(fileManager.fileExists(atPath: try core.managedMediaPath(id: item.id)))
        #expect(fileManager.fileExists(atPath: try core.thumbnailPath(id: item.id)))
    }
    #expect(try core.listOverlays().map(\.id) == expectedOverlays.map(\.id))
    #expect(!fileManager.fileExists(atPath: data.appendingPathComponent("models").path))
}
