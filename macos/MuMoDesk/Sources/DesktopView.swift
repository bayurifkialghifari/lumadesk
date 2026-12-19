import MuMoDeskCore
import MuMoDeskEngine
import SwiftUI

extension OverlayInstance: @retroactive Identifiable {}
extension DesktopSceneSummary: @retroactive Identifiable {}

/// The overlays on the desktop with their controls, and the saved scenes.
struct DesktopView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: DesktopSceneSummary?
    @State private var newName = ""
    @State private var deleting: DesktopSceneSummary?
    @State private var confirmsClear = false

    var body: some View {
        @Bindable var model = model
        List {
            Section("On the Desktop") {
                if model.desktop.isEmpty {
                    Text("Nothing on the desktop. Choose Add to Desktop on an animation to place it here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.desktop) { overlay in
                    OverlayRow(overlay: overlay, item: model.library[overlay.mediaId])
                }
            }
            Section {
                ForEach(model.scenes) { scene in
                    sceneRow(scene)
                }
                Button("Save Desktop as Scene…", systemImage: "plus") { model.isNamingScene = true }
                    .disabled(model.desktop.isEmpty)
            } header: {
                Text("Scenes")
            } footer: {
                Text("A scene remembers every overlay and where it sits on its display.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Desktop")
        .navigationSubtitle(model.desktop.count == 1 ? "1 overlay" : "\(model.desktop.count) overlays")
        .toolbar {
            ToolbarItemGroup {
                Button(
                    model.isAnyOverlayPlaying ? "Pause All" : "Play All",
                    systemImage: model.isAnyOverlayPlaying ? "pause.fill" : "play.fill"
                ) { model.patchAllOverlays(OverlayBatchPatch(isPlaying: !model.isAnyOverlayPlaying, isActive: nil, clickThrough: nil)) }
                    .help(model.isAnyOverlayPlaying ? "Pause all overlays" : "Play all overlays")
                Button(
                    model.isAnyOverlayShown ? "Hide All" : "Show All",
                    systemImage: model.isAnyOverlayShown ? "eye.slash" : "eye"
                ) { model.patchAllOverlays(OverlayBatchPatch(isPlaying: nil, isActive: !model.isAnyOverlayShown, clickThrough: nil)) }
                    .help(model.isAnyOverlayShown ? "Hide all overlays" : "Show all overlays")
                Button("Remove All", systemImage: "trash") { confirmsClear = true }
                    .help("Remove all overlays from the desktop")
            }
        }
        .disabled(model.desktop.isEmpty && model.scenes.isEmpty)
        .confirmationDialog("Remove all overlays from the desktop?", isPresented: $confirmsClear) {
            Button("Remove All", role: .destructive) { model.clearDesktop() }
        } message: {
            Text("The animations stay in your collection, and saved scenes are kept.")
        }
        .confirmationDialog(
            "Delete the scene “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete Scene", role: .destructive) { if let deleting { model.deleteScene(deleting.id) } }
        }
        .alert(
            "Rename Scene",
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
        ) {
            TextField("Name", text: $newName)
            Button("Rename") { if let renaming { model.renameScene(renaming.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func sceneRow(_ scene: DesktopSceneSummary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.on.rectangle")
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(scene.name)
                Text(scene.itemCount == 1 ? "1 overlay" : "\(scene.itemCount) overlays")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Apply") { model.applyScene(scene.id) }
                .help("Replace the overlays on the desktop with this scene")
            Menu {
                Button("Update with Current Desktop") { model.updateScene(scene.id) }
                    .disabled(model.desktop.isEmpty)
                Button("Rename…") {
                    newName = scene.name
                    renaming = scene
                }
                Button("Duplicate") { model.duplicateScene(scene.id) }
                Divider()
                Button("Delete…", role: .destructive) { deleting = scene }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .labelStyle(.iconOnly)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }
}

/// One overlay: what it shows, quick toggles, and its size, opacity, and speed.
private struct OverlayRow: View {
    let overlay: OverlayInstance
    let item: MediaItem?
    @Environment(AppModel.self) private var model
    @State private var adjusts = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let item {
                    MediaThumbnail(item: item, size: CGSize(width: 48, height: 36))
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 48, height: 36)
            .opacity(overlay.isActive ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 2) {
                Text(item?.displayName ?? "Missing animation").lineLimit(1)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            HStack(spacing: 4) {
                toggle(overlay.isPlaying, on: ("Pause", "pause.fill"), off: ("Play", "play.fill")) {
                    model.updateOverlay(overlay.id, OverlayPatch(isPlaying: !overlay.isPlaying))
                }
                toggle(overlay.isActive, on: ("Hide", "eye"), off: ("Show", "eye.slash")) {
                    model.updateOverlay(overlay.id, OverlayPatch(isActive: !overlay.isActive))
                }
                toggle(overlay.clickThrough, on: ("Allow Clicks", "cursorarrow.slash"), off: ("Click Through", "cursorarrow")) {
                    model.updateOverlay(overlay.id, OverlayPatch(clickThrough: !overlay.clickThrough))
                }
                Button("Adjust", systemImage: "slider.horizontal.3") { adjusts = true }
                    .help("Size, opacity, and speed")
                    .popover(isPresented: $adjusts, arrowEdge: .bottom) {
                        OverlayAdjustments(overlay: overlay)
                    }
                Button("Remove from Desktop", systemImage: "xmark") { model.removeOverlay(overlay.id) }
                    .help("Remove from desktop")
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
        }
        .padding(.vertical, 2)
    }

    private var summary: String {
        var parts = ["\(Int(overlay.width)) pt", "\(Int((overlay.opacity * 100).rounded()))%", "\(overlay.speed.formatted())×"]
        if !overlay.isActive { parts.insert("Hidden", at: 0) }
        if overlay.clickThrough { parts.append("Click-through") }
        return parts.joined(separator: " · ")
    }

    private func toggle(
        _ isOn: Bool, on: (String, String), off: (String, String), action: @escaping () -> Void
    ) -> some View {
        let (title, symbol) = isOn ? on : off
        return Button(title, systemImage: symbol, action: action).help(title)
    }
}

/// Size, opacity, and speed; each is saved when a slider is let go, not on every step.
private struct OverlayAdjustments: View {
    let overlay: OverlayInstance
    @Environment(AppModel.self) private var model
    @State private var width = 0.0
    @State private var opacity = 0.0
    @State private var speed = 0.0

    var body: some View {
        Form {
            LabeledContent("Width") {
                Slider(value: $width, in: 64...2048, step: 8) { editing in
                    if !editing { model.updateOverlay(overlay.id, OverlayPatch(width: width)) }
                }
                Text("\(Int(width)) pt").monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            LabeledContent("Opacity") {
                Slider(value: $opacity, in: 0.1...1, step: 0.05) { editing in
                    if !editing { model.updateOverlay(overlay.id, OverlayPatch(opacity: opacity)) }
                }
                Text("\(Int((opacity * 100).rounded()))%").monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            Picker("Speed", selection: $speed) {
                ForEach([0.25, 0.5, 1, 1.5, 2, 3, 4], id: \.self) { Text("\($0.formatted())×").tag($0) }
            }
            .onChange(of: speed) { _, new in
                if new != overlay.speed { model.updateOverlay(overlay.id, OverlayPatch(speed: new)) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 340)
        .onAppear {
            width = overlay.width
            opacity = overlay.opacity
            speed = overlay.speed
        }
    }
}
