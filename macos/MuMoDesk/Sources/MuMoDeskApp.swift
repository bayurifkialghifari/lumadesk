import AppKit
import MuMoDeskCore
import SwiftUI

@main
struct MuMoDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        let model = delegate.model
        Window("MuMoDesk", id: "main") {
            RootView(delegate: delegate)
                .environment(model)
                .frame(minWidth: 820, minHeight: 600)
        }
        .defaultSize(width: 1120, height: 720)
        .commands { AppCommands(model: model) }

        Settings {
            SettingsView().environment(model)
        }

        MenuBarExtra("MuMoDesk", systemImage: "rectangle.stack") {
            MenuBarContent(delegate: delegate).environment(model)
        }
    }
}

/// Owns the model, so the library opens and overlays come back even when no window is shown.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    /// Set by the first view that can open windows; the Dock and the menu bar use it.
    var openMainWindow: (() -> Void)?
    var openSettings: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await model.start()
            // `-MuMoDeskStartHidden YES` starts with only the menu bar item, the state benchmarks
            // measure as idle; without Accessibility access the window cannot be closed by a script.
            if UserDefaults.standard.bool(forKey: "MuMoDeskStartHidden") {
                NSApp.windows.first { $0.identifier?.rawValue == "main" }?.close()
            }
            #if DEBUG
            await showDebugScreen()
            #endif
        }
    }

    /// Clicking the Dock icon with no window open brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openMainWindow?() }
        return true
    }

    /// Closing the window keeps overlays on the desktop unless the user chose otherwise.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(model.settings?.closeToTray ?? true)
    }

    #if DEBUG
    /// Development only: `-MuMoDeskShow desktop|gallery|inspector|creator|settings` opens a screen,
    /// so screenshots can be taken without clicking.
    private func showDebugScreen() async {
        guard let screen = UserDefaults.standard.string(forKey: "MuMoDeskShow") else { return }
        try? await Task.sleep(for: .seconds(1))
        switch screen {
        case "desktop": model.sidebar = .desktop
        case "gallery": model.sidebar = .gallery
        case "inspector", "creator":
            guard let first = model.items.first else { return }
            model.selection = [first.id]
            if screen == "creator" { model.editing = first }
        case "settings": openSettings?()
        default: break
        }
    }
    #endif
}

private struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Import…") { model.isImporting = true }
                .keyboardShortcut("o")
            Button("Edit in Creator Studio…") { model.editSelection() }
                .keyboardShortcut("e")
                .disabled(model.selection.count != 1)
        }
        CommandGroup(after: .sidebar) {
            Button("Collection") { model.sidebar = .all }.keyboardShortcut("1")
            Button("Desktop") { model.sidebar = .desktop }.keyboardShortcut("2")
            Button("Community Gallery") { model.sidebar = .gallery }.keyboardShortcut("3")
            Divider()
            Button(model.showsInspector ? "Hide Inspector" : "Show Inspector") {
                model.showsInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
        }
        CommandMenu("Overlays") {
            OverlayCommands(model: model)
            Divider()
            Button("Save Desktop as Scene…") { model.isNamingScene = true }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.desktop.isEmpty)
        }
    }
}

/// Pause, show, and scene controls shared by the Overlays menu and the menu bar.
private struct OverlayCommands: View {
    let model: AppModel

    var body: some View {
        Button(model.isAnyOverlayPlaying ? "Pause All Overlays" : "Play All Overlays") {
            model.patchAllOverlays(OverlayBatchPatch(isPlaying: !model.isAnyOverlayPlaying, isActive: nil, clickThrough: nil))
        }
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .disabled(model.desktop.isEmpty)
        Button(model.isAnyOverlayShown ? "Hide All Overlays" : "Show All Overlays") {
            model.patchAllOverlays(OverlayBatchPatch(isPlaying: nil, isActive: !model.isAnyOverlayShown, clickThrough: nil))
        }
        .keyboardShortcut("h", modifiers: [.command, .shift])
        .disabled(model.desktop.isEmpty)
        if !model.scenes.isEmpty {
            Menu("Apply Scene") {
                ForEach(model.scenes) { scene in
                    Button(scene.name) { model.applyScene(scene.id) }
                }
            }
        }
    }
}

private struct MenuBarContent: View {
    let delegate: AppDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open MuMoDesk") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Divider()
        OverlayCommands(model: model)
        Divider()
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Button("Quit MuMoDesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

struct RootView: View {
    let delegate: AppDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var sceneName = ""

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.phase {
            case .starting:
                ProgressView("Opening your library")
            case let .failed(message):
                ContentUnavailableView(
                    "The library could not be opened", systemImage: "exclamationmark.triangle",
                    description: Text(message))
            case .ready:
                NavigationSplitView {
                    Sidebar()
                } detail: {
                    switch model.sidebar ?? .all {
                    case .desktop: DesktopView()
                    case .gallery: GalleryView()
                    case .all, .favorites, .tag: CollectionView()
                    }
                }
            }
        }
        .onAppear {
            let (openWindow, openSettings) = (openWindow, openSettings)
            delegate.openMainWindow = { openWindow(id: "main") }
            delegate.openSettings = { openSettings() }
        }
        .fileImporter(
            isPresented: $model.isImporting, allowedContentTypes: [.image, .movie, .audio],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { model.importFiles(urls) }
        }
        .alert("Save Desktop as Scene", isPresented: $model.isNamingScene) {
            TextField("Name", text: $sceneName)
            Button("Save") {
                model.saveScene(named: sceneName)
                sceneName = ""
            }
            Button("Cancel", role: .cancel) { sceneName = "" }
        } message: {
            Text("Saves every overlay and where it sits.")
        }
        .alert(
            "MuMoDesk", isPresented: Binding(
                get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.notice ?? "")
        }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Section("Collection") {
                Label("All Animations", systemImage: "square.grid.2x2").tag(SidebarItem.all)
                Label("Favorites", systemImage: "heart").tag(SidebarItem.favorites)
            }
            if !model.tags.isEmpty {
                Section("Tags") {
                    ForEach(model.tags, id: \.self) { tag in
                        Label(tag, systemImage: "tag").tag(SidebarItem.tag(tag))
                    }
                }
            }
            Section("Desktop") {
                Label("Overlays & Scenes", systemImage: "macwindow.on.rectangle").tag(SidebarItem.desktop)
            }
            Section("Discover") {
                Label("Community Gallery", systemImage: "globe").tag(SidebarItem.gallery)
            }
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 200)
    }
}
