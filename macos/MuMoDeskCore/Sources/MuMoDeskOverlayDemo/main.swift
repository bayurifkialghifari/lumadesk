// Shows real overlays on the desktop without the full app:
//   swift run MuMoDeskOverlayDemo [--data <folder>] <media file>...
// Without --data it uses a throwaway library in the temporary folder. Quit with Ctrl-C.
import AppKit
import MuMoDeskCore
import MuMoDeskEngine

var arguments = Array(CommandLine.arguments.dropFirst())
var dataRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("MuMoDeskOverlayDemo-\(UUID().uuidString)").path
if let flag = arguments.firstIndex(of: "--data"), arguments.indices.contains(flag + 1) {
    dataRoot = arguments[flag + 1]
    arguments.removeSubrange(flag...(flag + 1))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    do {
        let core = try MuMoDeskCore.open(dataRoot: dataRoot)
        for (index, path) in arguments.enumerated() {
            let outcome = try core.importFile(path: path)
            let item = switch outcome {
            case let .imported(item), let .duplicate(item): item
            }
            _ = try core.createOverlay(input: NewOverlay(
                mediaId: item.id, monitorId: nil, x: 120 + Double(index) * 260, y: 160))
        }
        let controller = OverlayController(core: core)
        controller.onError = { print("overlay error:", $0) }
        Task { @MainActor in
            await controller.sync()
            await controller.waitForRendering()
            print("showing \(controller.overlayIDs.count) overlays from \(dataRoot)")
        }
        withExtendedLifetime(controller) { app.run() }
    } catch {
        print("demo failed:", error)
    }
}
