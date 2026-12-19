import AppKit
import Foundation
import MuMoDeskCore
@testable import MuMoDeskEngine
import Testing

private let gallery = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("src/assets/gallery")

private final class LowPowerSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor
private func settle(_ until: @MainActor () -> Bool) async throws -> Bool {
    for _ in 0..<250 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    return until()
}

@MainActor
@Test func lifecycleMonitorPausesWhileAnyReasonHolds() async throws {
    let workspace = NotificationCenter()
    let system = NotificationCenter()
    let lowPower = LowPowerSwitch()
    let monitor = LifecycleMonitor(
        workspace: workspace, system: system, lowPowerMode: { lowPower.isOn })
    var changes: [Bool] = []
    monitor.onChange = { changes.append($0) }
    #expect(!monitor.isPaused)

    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    #expect(try await settle { monitor.isPaused })
    workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(try await settle { monitor.reasons == [.sessionInactive] })
    workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    #expect(try await settle { !monitor.isPaused })

    lowPower.isOn = true
    system.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
    #expect(try await settle { monitor.reasons == [.lowPowerMode] })
    lowPower.isOn = false
    system.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
    #expect(try await settle { !monitor.isPaused })
    #expect(changes == [true, false, true, false], "only flips are reported")

    let startsInLowPower = LifecycleMonitor(
        workspace: NotificationCenter(), system: NotificationCenter(), lowPowerMode: { true })
    #expect(startsInLowPower.isPaused)
}

@MainActor
@Test func systemPauseStopsOverlaysWithoutTouchingTheSavedPlayState() async throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LifecycleTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let core = try MuMoDeskCore.open(dataRoot: root.path)
    guard case let .imported(item) = try core.importFile(
        path: gallery.appendingPathComponent("pixel-bloom.gif").path) else {
        Issue.record("import failed"); return
    }
    let playing = try core.createOverlay(input: NewOverlay(mediaId: item.id, monitorId: nil, x: 80, y: 200))
    let stopped = try core.createOverlay(input: NewOverlay(mediaId: item.id, monitorId: nil, x: 420, y: 200))
    _ = try core.updateOverlay(id: stopped.id, patch: OverlayPatch(isPlaying: false))

    let workspace = NotificationCenter()
    let controller = OverlayController(
        core: core,
        lifecycle: LifecycleMonitor(
            workspace: workspace, system: NotificationCenter(), lowPowerMode: { false }))
    await controller.sync()
    await controller.waitForRendering()
    let playingLayer = try #require(controller.panel(for: playing.id)).contentLayer
    let stoppedLayer = try #require(controller.panel(for: stopped.id)).contentLayer
    #expect(playingLayer.speed == 1)
    #expect(stoppedLayer.speed == 0)

    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    #expect(try await settle { playingLayer.speed == 0 })
    #expect(try core.overlay(id: playing.id).isPlaying, "the saved state is not a system pause")

    // A re-sync or a new render while asleep keeps everything still.
    _ = try core.updateOverlay(id: playing.id, patch: OverlayPatch(
        monitorId: nil, x: nil, y: nil, width: 200, opacity: nil, speed: nil, flipHorizontal: nil,
        removeBackground: nil, clickThrough: nil, isPlaying: nil, zOrder: nil, isActive: nil))
    await controller.sync()
    await controller.waitForRendering()
    #expect(playingLayer.speed == 0)

    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(try await settle { playingLayer.speed == 1 })
    #expect(stoppedLayer.speed == 0, "an overlay the user paused stays paused after wake")
}

@MainActor
@Test func overlaysOpenedInLowPowerModeStartStill() async throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LifecycleTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let core = try MuMoDeskCore.open(dataRoot: root.path)
    guard case let .imported(item) = try core.importFile(
        path: gallery.appendingPathComponent("pixel-bloom.gif").path) else {
        Issue.record("import failed"); return
    }
    let overlay = try core.createOverlay(input: NewOverlay(mediaId: item.id, monitorId: nil, x: 80, y: 200))
    let controller = OverlayController(
        core: core,
        lifecycle: LifecycleMonitor(
            workspace: NotificationCenter(), system: NotificationCenter(), lowPowerMode: { true }))
    await controller.sync()
    await controller.waitForRendering()
    #expect(try #require(controller.panel(for: overlay.id)).contentLayer.speed == 0)
}
