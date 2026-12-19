import AppKit
import Foundation
import MuMoDeskCore
import Testing

private let gallery = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("src/assets/gallery")

@MainActor
private func eventually(_ condition: () throws -> Bool) async throws -> Bool {
    for _ in 0..<250 where try !condition() { try await Task.sleep(for: .milliseconds(20)) }
    return try condition()
}

@MainActor
private func openModel() async throws -> (AppModel, URL) {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppModelTests-\(UUID().uuidString)", isDirectory: true)
    let model = AppModel(dataRoot: root.path, legacyRoot: root.appendingPathComponent("none").path)
    await model.start()
    guard case .ready = model.phase else { throw CancellationError() }
    return (model, root)
}

@MainActor
@Test func importsFiltersAndRemovesAnimations() async throws {
    let (model, root) = try await openModel()
    defer { try? FileManager.default.removeItem(at: root) }
    let files = try FileManager.default.contentsOfDirectory(at: gallery, includingPropertiesForKeys: nil)
        .filter { ["gif", "png", "webp"].contains($0.pathExtension) }
    model.importFiles(files + [root.appendingPathComponent("missing.gif")])
    #expect(try await eventually { model.items.count == files.count })
    #expect(try await eventually { model.notice?.contains("missing.gif") == true },
            "a failed import is reported by file name")

    let first = try #require(model.items.first)
    model.setFavorite([first.id], true)
    #expect(try await eventually { model.items.first { $0.id == first.id }?.isFavorite == true })
    model.sidebar = .favorites
    #expect(try await eventually { model.items.map(\.id) == [first.id] })

    model.sidebar = .all
    model.search = String(first.displayName.prefix(4))
    #expect(try await eventually { model.items.contains { $0.id == first.id } })
    model.search = ""

    model.selection = [first.id]
    model.delete([first.id])
    #expect(try await eventually { model.items.count == files.count - 1 })
    #expect(model.selection.isEmpty, "a removed item leaves the selection")
}

@MainActor
@Test func addToDesktopCascadesNewOverlays() async throws {
    let (model, root) = try await openModel()
    defer { try? FileManager.default.removeItem(at: root) }
    model.importFiles(try FileManager.default.contentsOfDirectory(at: gallery, includingPropertiesForKeys: nil))
    #expect(try await eventually { model.items.count >= 2 })
    let ids = Set(model.items.prefix(2).map(\.id))

    model.addToDesktop(ids)
    let core = try MuMoDeskCore.open(dataRoot: root.path)
    #expect(try await eventually { try core.listOverlays().count == 2 })
    model.addToDesktop([ids.first!])
    #expect(try await eventually { try core.listOverlays().count == 3 })
    let overlays = try core.listOverlays().sorted { $0.x < $1.x }
    #expect(overlays[1].x - overlays[0].x == 24)
    #expect(overlays[2].y - overlays[1].y == 24, "each new overlay steps down from the last")
}
