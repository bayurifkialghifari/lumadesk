import MuMoDeskCore
import ServiceManagement
import SwiftUI

/// The Settings window (⌘,).
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let settings = model.settings {
                TabView {
                    GeneralSettings(settings: settings)
                        .tabItem { Label("General", systemImage: "gearshape") }
                    OverlaySettings(settings: settings)
                        .tabItem { Label("Overlays", systemImage: "macwindow.on.rectangle") }
                    StorageSettings()
                        .tabItem { Label("Storage", systemImage: "internaldrive") }
                }
            } else {
                ProgressView()
            }
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSettings: View {
    let settings: AppSettings
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Picker("Appearance", selection: binding(\.theme)) {
                Text("System").tag("system")
                Text("Dark").tag("dark")
            }
            Toggle("Open at login", isOn: Binding(get: { settings.launchAtLogin }, set: setLaunchAtLogin))
            Toggle("Show overlays again when MuMoDesk opens", isOn: binding(\.restoreOverlays))
            Toggle("Keep running in the menu bar when the window closes", isOn: binding(\.closeToTray))
        }
        .formStyle(.grouped)
    }

    private func binding<T>(_ field: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: field] }, set: { value in model.updateSettings { $0[keyPath: field] = value } })
    }

    /// The login item is the system's to keep; the setting only follows what it accepted.
    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            model.updateSettings { $0.launchAtLogin = enabled }
        } catch {
            model.notice = "Open at login could not be changed: \(error.localizedDescription)"
        }
    }
}

private struct OverlaySettings: View {
    let settings: AppSettings
    @Environment(AppModel.self) private var model
    @State private var width = 0.0
    @State private var opacity = 0.0

    var body: some View {
        Form {
            Section {
                LabeledContent("Width") {
                    Slider(value: $width, in: 64...2048, step: 8) { editing in
                        if !editing { model.updateSettings { $0.defaultOverlayWidth = UInt32(width) } }
                    }
                    Text("\(Int(width)) pt").monospacedDigit().frame(width: 64, alignment: .trailing)
                }
                LabeledContent("Opacity") {
                    Slider(value: $opacity, in: 0.1...1, step: 0.05) { editing in
                        if !editing { model.updateSettings { $0.defaultOpacity = opacity } }
                    }
                    Text("\(Int((opacity * 100).rounded()))%").monospacedDigit().frame(width: 64, alignment: .trailing)
                }
                Picker("Speed", selection: Binding(
                    get: { settings.defaultSpeed },
                    set: { value in model.updateSettings { $0.defaultSpeed = value } })
                ) {
                    ForEach([0.25, 0.5, 1, 1.5, 2, 3, 4], id: \.self) { Text("\($0.formatted())×").tag($0) }
                }
            } header: {
                Text("New Overlays")
            } footer: {
                Text("Overlays pause by themselves while the display sleeps, another user is signed in, or Low Power Mode is on.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            width = Double(settings.defaultOverlayWidth)
            opacity = settings.defaultOpacity
        }
    }
}

private struct StorageSettings: View {
    @Environment(AppModel.self) private var model
    @State private var cacheBytes: Int64?
    @State private var confirmsClear = false

    var body: some View {
        Form {
            LabeledContent("Library") {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.dataRootURL])
                }
            }
            LabeledContent("Generated files") {
                Text(cacheBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "…").monospacedDigit()
                Button("Clear…") { confirmsClear = true }
            }
        }
        .formStyle(.grouped)
        .task { await measure() }
        .confirmationDialog("Clear generated files?", isPresented: $confirmsClear) {
            Button("Clear", role: .destructive) {
                model.clearGeneratedCache()
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    await measure()
                }
            }
        } message: {
            Text("Masks, frames, and thumbnails are made again when they are needed. Your animations are not touched.")
        }
    }

    private func measure() async {
        let root = model.dataRootURL
        cacheBytes = await Task.detached(priority: .utility) {
            ["masks", "frames", "thumbnails"].reduce(Int64(0)) { total, folder in
                total + folderSize(root.appendingPathComponent(folder))
            }
        }.value
    }
}

private func folderSize(_ url: URL) -> Int64 {
    let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
    var total: Int64 = 0
    while let file = files?.nextObject() as? URL {
        total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    return total
}
