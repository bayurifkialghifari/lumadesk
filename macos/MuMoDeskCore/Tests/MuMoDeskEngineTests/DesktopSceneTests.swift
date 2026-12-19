import CoreGraphics
import Foundation
import MuMoDeskCore
@testable import MuMoDeskEngine
import Testing

private let gallery = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("src/assets/gallery")

private let laptop = Display(name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isPrimary: true)
private let external = Display(name: "Studio", frame: CGRect(x: 1512, y: -200, width: 2560, height: 1440), isPrimary: false)

@Test func scenesKeepPositionsRelativeToTheirDisplay() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DesktopSceneTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let core = try MuMoDeskCore.open(dataRoot: root.path)
    guard case let .imported(item) = try core.importFile(
        path: gallery.appendingPathComponent("pixel-bloom.gif").path) else {
        Issue.record("import failed"); return
    }
    let onExternal = try core.createOverlay(input: NewOverlay(
        mediaId: item.id, monitorId: nil, x: 1512 + 1280, y: -200 + 360))
    let onLaptop = try core.createOverlay(input: NewOverlay(mediaId: item.id, monitorId: nil, x: 1500, y: 900))

    let items = try DesktopScenes.capture([onExternal, onLaptop], displays: [laptop, external])
    #expect(items.map(\.monitorName) == ["Studio", "Built-in"], "found by where the overlay sits")
    #expect(items[0].normalizedX == 0.5 && items[0].normalizedY == 0.25)

    let scene = try core.createDesktopScene(name: "Two displays", items: items)
    let laidOut = try DesktopScenes.replacements(for: scene, displays: [laptop, external], core: core)
    #expect(abs(laidOut[0].x - 2792) < 0.001 && abs(laidOut[0].y - 160) < 0.001)
    let size = OverlayLayout.size(
        width: onLaptop.width,
        contentSize: try OverlaySource.load(core: core, mediaId: item.id).editedSize)
    #expect(abs(laidOut[1].x - (1512 - size.width)) < 0.001, "kept inside its display")
    #expect(abs(laidOut[1].y - (982 - size.height)) < 0.001)

    let unplugged = try DesktopScenes.replacements(for: scene, displays: [laptop], core: core)
    #expect(unplugged[0].monitorId == "Built-in", "a missing display falls back to the primary one")
    #expect(abs(unplugged[0].x - 756) < 0.001)
    #expect(throws: DesktopSceneError.noDisplay) {
        try DesktopScenes.replacements(for: scene, displays: [], core: core)
    }
}
