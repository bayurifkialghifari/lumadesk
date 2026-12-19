import AppKit
import MuMoDeskCore
import SwiftUI

extension GalleryItem: @retroactive Identifiable {}

/// The Community Gallery: animations shared under open licenses, ready to add to the collection.
struct GalleryView: View {
    @Environment(AppModel.self) private var model

    private var subtitle: String {
        switch model.gallery.source {
        case .cache: "Offline · saved catalog"
        case .bundled: "Offline · built-in catalog"
        case .network, nil: model.gallery.items.count == 1 ? "1 animation" : "\(model.gallery.items.count) animations"
        }
    }

    var body: some View {
        Group {
            if model.gallery.items.isEmpty {
                if model.gallery.isLoading {
                    ProgressView("Loading the Gallery")
                } else {
                    ContentUnavailableView {
                        Label("The Gallery is empty", systemImage: "globe")
                    } actions: {
                        Button("Try Again") { model.loadGallery(refresh: true) }
                    }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 16)], spacing: 16) {
                        ForEach(model.gallery.items) { GalleryCard(item: $0) }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Community Gallery")
        .navigationSubtitle(subtitle)
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { model.loadGallery(refresh: true) }
                .help("Check for new animations")
                .disabled(model.gallery.isLoading)
        }
        .task { model.loadGallery() }
    }
}

private struct GalleryCard: View {
    let item: GalleryItem
    @Environment(AppModel.self) private var model
    @State private var preview: NSImage?

    private var isImporting: Bool { model.gallery.importing.contains(item.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if let preview {
                    Image(nsImage: preview).resizable().scaledToFit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 140)
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                Text("\(item.author) · \(item.licenseName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack {
                Button(isImporting ? "Adding…" : "Add to Collection") { model.importGalleryItem(item.id) }
                    .disabled(isImporting)
                Spacer()
                if let source = URL(string: item.sourceUrl) {
                    Link(destination: source) { Label("Source", systemImage: "arrow.up.right.square") }
                        .labelStyle(.iconOnly)
                        .help("Open the original page")
                }
            }
        }
        .padding(8)
        .help(item.description)
        .task(id: item.id) {
            guard let url = await model.galleryPreview(item.id) else { return }
            preview = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        }
    }
}
