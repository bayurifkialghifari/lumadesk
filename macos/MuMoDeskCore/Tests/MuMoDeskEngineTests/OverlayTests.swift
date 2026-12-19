import AppKit
import Foundation
import MuMoDeskCore
@testable import MuMoDeskEngine
import Testing

// MARK: - Layout and playback rules (v0.7.0 parity)

@Test func overlaySizeKeepsAspectAndBoundsExtremeMedia() {
    #expect(OverlayLayout.size(width: 320, contentSize: CGSize(width: 1920, height: 1080))
        == CGSize(width: 320, height: 180))
    let portrait = OverlayLayout.size(width: 320, contentSize: CGSize(width: 1, height: 10_000))
    #expect(Double(portrait.height) == OverlayLayout.maxDimension)
    #expect(portrait.width >= 1)
}

@Test func storedTopLeftPositionsRoundTripThroughAppKitFrames() {
    let size = CGSize(width: 200, height: 100)
    let frame = OverlayLayout.frame(x: 40, y: 60, size: size, primaryHeight: 1000)
    #expect(frame == CGRect(x: 40, y: 840, width: 200, height: 100))
    #expect(OverlayLayout.position(of: frame, primaryHeight: 1000) == CGPoint(x: 40, y: 60))
    // A display above the primary one has negative stored y and a frame above 1000.
    #expect(OverlayLayout.frame(x: 0, y: -500, size: size, primaryHeight: 1000).minY == 1400)
}

@Test func playbackScheduleMatchesTheV070Player() {
    let loop = PlaybackSchedule(durationsMs: [100, 100, 0, 50], speed: 2, mode: .loop)
    #expect(loop.frames == [0, 1, 2, 3])
    // 100/2, 100/2, then the 16 ms floor for 0 ms and 25 ms frames.
    #expect(loop.duration == Double(50 + 50 + 16 + 25) / 1000)
    #expect(loop.keyTimes.first == 0)
    #expect(loop.keyTimes.count == loop.frames.count + 1 && loop.keyTimes.last == 1)
    #expect(loop.repeats)

    let pingPong = PlaybackSchedule(durationsMs: [40, 40, 40, 40], speed: 1, mode: .pingPong)
    #expect(pingPong.frames == [0, 1, 2, 3, 2, 1])
    #expect(pingPong.keyTimes == [0.0, 1, 2, 3, 4, 5, 6].map { $0 / 6 })

    let once = PlaybackSchedule(durationsMs: [40, 40], speed: 1, mode: .once)
    #expect(!once.repeats)
}

@Test func frameBudgetOnlyShrinksAnimationsThatDoNotFit() {
    #expect(FrameBudget.scale(1, editedSize: CGSize(width: 480, height: 480), frameCount: 24) == 1)
    let long = FrameBudget.scale(1, editedSize: CGSize(width: 1920, height: 1080), frameCount: 300)
    let bytes = 300 * 1920 * 1080 * 4 * Double(long * long)
    #expect(long < 1)
    #expect(abs(bytes - FrameBudget.bytes) < 1024)
}

// MARK: - Controller against a real library and real windows

private func eventually(
    _ condition: @MainActor () throws -> Bool, timeout: Duration = .seconds(5)
) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}

@MainActor
@Test func controllerShowsAnimatesAndRemovesOverlayPanels() async throws {
    _ = NSApplication.shared
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("OverlayTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let core = try MuMoDeskCore.open(dataRoot: scratch.path)
    let gif = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("src/assets/gallery/pixel-bloom.gif")
    guard case let .imported(item) = try core.importFile(path: gif.path) else {
        Issue.record("The Gallery GIF must import")
        return
    }
    var overlay = try core.createOverlay(
        input: NewOverlay(mediaId: item.id, monitorId: nil, x: 100, y: 120))
    overlay = try core.updateOverlay(id: overlay.id, patch: OverlayPatch(
        monitorId: nil, x: nil, y: nil, width: 160, opacity: 0.8, speed: nil,
        flipHorizontal: nil, removeBackground: nil, clickThrough: nil, isPlaying: nil,
        zOrder: nil, isActive: nil))

    let controller = OverlayController(core: core)
    await controller.sync()
    await controller.waitForRendering()

    let panel = try #require(controller.panel(for: overlay.id))
    let primaryHeight = Double(try #require(NSScreen.screens.first).frame.height)
    let height = 160 * Double(item.height) / Double(item.width)
    #expect(panel.frame == OverlayLayout.frame(
        x: 100, y: 120, size: CGSize(width: 160, height: height), primaryHeight: primaryHeight))
    #expect(panel.isVisible)
    #expect(panel.alphaValue == 0.8)
    let animation = try #require(
        panel.contentLayer.animation(forKey: "frames") as? CAKeyframeAnimation)
    #expect(animation.values?.count == Int(item.frameCount))
    let frame = try #require(animation.values?.first as? IOSurface)
    // Crop-aware decode: 160 pt on this screen's backing scale, never above the source size.
    let backing = Double(panel.screen?.backingScaleFactor ?? 2)
    #expect(Double(frame.width) <= min(Double(item.width), 160 * backing) + 1)

    panel.onAction?(.togglePlayback)
    #expect(try await eventually { try !core.overlay(id: overlay.id).isPlaying })
    #expect(try await eventually { panel.contentLayer.speed == 0 })

    panel.onAction?(.duplicate)
    #expect(try await eventually { controller.overlayIDs.count == 2 })
    // The copy shows the same pixels, so it plays the very same frames instead of a second set.
    await controller.waitForRendering()
    let copyID = try #require(controller.overlayIDs.first { $0 != overlay.id })
    let copy = try #require(controller.panel(for: copyID)?.contentLayer
        .animation(forKey: "frames") as? CAKeyframeAnimation)
    #expect((copy.values?.first as? IOSurface) === frame)

    panel.onAction?(.close)
    #expect(try await eventually { controller.overlayIDs.count == 1 })
    #expect(try core.listOverlays().count == 1)
    #expect(!panel.isVisible)
}

@Test func previewsAreEditedAndSizedForTheirBox() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("PreviewTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let core = try MuMoDeskCore.open(dataRoot: root.path)
    let gif = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("src/assets/gallery/pixel-bloom.gif")
    guard case let .imported(item) = try core.importFile(path: gif.path) else {
        Issue.record("import failed"); return
    }
    _ = try core.updateEditRecipe(id: item.id, patch: EditRecipePatch(
        crop: nil, rotationDegrees: 90, flipHorizontal: nil, backgroundRemoval: nil,
        brightness: nil, contrast: nil, saturation: nil))
    let previewer = MediaPreviewer(core: core)

    let poster = try await previewer.poster(mediaId: item.id, width: 60, backingScale: 2)
    #expect(poster.height > poster.width, "the recipe's quarter turn is applied")
    #expect(poster.width <= 120 + 1, "decoded no larger than 60 points at 2x")

    let (frames, schedule) = try await previewer.animation(mediaId: item.id, width: 60, backingScale: 2)
    #expect(frames.count == Int(item.frameCount))
    #expect(schedule.repeats)
    #expect(!MediaPreviewer.canDraw(.video) && !MediaPreviewer.canDraw(.audio))
}

@Test func frameSurfacesKeepPixelsAndColourSpace() throws {
    // RGBA, premultiplied: opaque red, half-transparent green, clear, opaque white.
    let rgba: [UInt8] = [255, 0, 0, 255, 0, 128, 0, 128, 0, 0, 0, 0, 255, 255, 255, 255]
    let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    let image = try #require(CGImage(
        width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: space,
        bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent))

    let surface = try FrameSurface.make(image)
    surface.lock(options: .readOnly, seed: nil)
    defer { surface.unlock(options: .readOnly, seed: nil) }
    var bgra: [UInt8] = []
    for row in 0..<2 {
        let start = surface.baseAddress.advanced(by: row * surface.bytesPerRow)
        bgra += Array(UnsafeRawBufferPointer(start: start, count: 8))
    }
    var expected: [UInt8] = []
    for pixel in stride(from: 0, to: rgba.count, by: 4) {
        expected += [rgba[pixel + 2], rgba[pixel + 1], rgba[pixel], rgba[pixel + 3]]
    }
    #expect(bgra == expected)
    let tag = IOSurfaceCopyValue(surface, kIOSurfaceColorSpace)
    #expect(tag.flatMap { CGColorSpace(propertyListPlist: $0) }?.name == CGColorSpace.displayP3)
}
