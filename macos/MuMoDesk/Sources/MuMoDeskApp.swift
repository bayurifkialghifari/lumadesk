import AppKit
import SwiftUI

@main
struct MuMoDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("MuMoDesk", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 440)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import…") { model.isImporting = true }
                    .keyboardShortcut("o")
                Button("Edit in Creator Studio…") { model.editSelection() }
                    .keyboardShortcut("e")
                    .disabled(model.selection.count != 1)
            }
            CommandGroup(after: .sidebar) {
                Button(model.showsInspector ? "Hide Inspector" : "Show Inspector") {
                    model.showsInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Overlays stay on the desktop after the window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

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
                    CollectionView()
                }
            }
        }
        .task { await model.start() }
        .fileImporter(
            isPresented: $model.isImporting, allowedContentTypes: [.image, .movie, .audio],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { model.importFiles(urls) }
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
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 200)
    }
}
