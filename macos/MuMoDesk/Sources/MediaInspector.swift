import MuMoDeskCore
import MuMoDeskEngine
import SwiftUI

/// Details of the selected animation, its name and tags, and what can be done with it.
struct MediaInspector: View {
    @Environment(AppModel.self) private var model

    private var selected: [MediaItem] { model.items.filter { model.selection.contains($0.id) } }

    var body: some View {
        let selected = selected
        if selected.count == 1, let item = selected.first {
            ItemInspector(item: item)
        } else if selected.count > 1 {
            ContentUnavailableView {
                Label("\(selected.count) Animations Selected", systemImage: "square.stack")
            } actions: {
                Button("Add to Desktop") { model.addToDesktop(model.selection) }
            }
        } else {
            ContentUnavailableView(
                "No Selection", systemImage: "info.circle",
                description: Text("Select an animation to see its details."))
        }
    }
}

private struct ItemInspector: View {
    let item: MediaItem
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var newTag = ""

    var body: some View {
        Form {
            Section {
                MediaThumbnail(item: item, size: CGSize(width: 240, height: 160), animates: true)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                TextField("Name", text: $name)
                    .onSubmit { model.rename(item.id, to: name) }
            }
            Section("Information") {
                LabeledContent("Format", value: item.formatLabel)
                LabeledContent("Size") { Text("\(item.sizeLabel) px").monospacedDigit() }
                LabeledContent("Frames") { Text("\(item.frameCount)").monospacedDigit() }
                LabeledContent("Duration", value: duration)
                LabeledContent("Added") { Text(item.createdAt, format: .dateTime.day().month().year()) }
            }
            Section("Tags") {
                ForEach(item.tags, id: \.self) { tag in
                    HStack {
                        Label(tag, systemImage: "tag")
                        Spacer()
                        Button("Remove \(tag)", systemImage: "xmark.circle.fill") {
                            model.replaceTags(item.id, item.tags.filter { $0 != tag })
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
                TextField("Add Tag", text: $newTag)
                    .onSubmit(addTag)
            }
            Section {
                Button("Add to Desktop", systemImage: "macwindow.badge.plus") { model.addToDesktop([item.id]) }
                    .disabled(!MediaPreviewer.canDraw(item.assetKind))
                Button("Edit in Creator Studio…", systemImage: "slider.horizontal.3") { model.editing = item }
                    .disabled(!MediaPreviewer.canDraw(item.assetKind))
                Button(
                    item.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: item.isFavorite ? "heart.slash" : "heart"
                ) { model.setFavorite([item.id], !item.isFavorite) }
            }
        }
        .formStyle(.grouped)
        .task(id: item.id) {
            name = item.displayName
            newTag = ""
        }
        .onChange(of: item.displayName) { name = $1 }
    }

    private var duration: String {
        if item.assetKind == .audio || item.assetKind == .video || item.frameCount > 1 {
            let seconds = (Double(item.durationMs) / 1000).formatted(.number.precision(.fractionLength(0...2)))
            return item.frameCount > 1 ? "\(seconds) s per loop" : "\(seconds) s"
        }
        return "Still image"
    }

    private func addTag() {
        let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        newTag = ""
        guard !tag.isEmpty, !item.tags.contains(tag) else { return }
        model.replaceTags(item.id, item.tags + [tag])
    }
}
