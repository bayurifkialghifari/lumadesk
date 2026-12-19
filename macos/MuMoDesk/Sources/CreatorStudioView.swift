import MuMoDeskCore
import SwiftUI

/// Creator Studio as a sheet: loads the item, then shows the editor.
struct CreatorStudioSheet: View {
    let item: MediaItem
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var creator: CreatorModel?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let creator {
                CreatorStudioView(creator: creator)
            } else if let loadError {
                ContentUnavailableView(
                    "This animation could not be opened", systemImage: "exclamationmark.triangle",
                    description: Text(loadError))
                    .toolbar { Button("Close") { dismiss() } }
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 880, minHeight: 580)
        .task {
            do { creator = try await model.creator(for: item) } catch {
                loadError = AppModel.message(for: error)
            }
        }
    }
}

private struct CreatorStudioView: View {
    @Bindable var creator: CreatorModel
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var isSaving = false
    @State private var saveError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                previewPane
                Divider()
                controls.frame(width: 340)
            }
            Divider()
            footer
        }
        .onAppear { creator.backingScale = displayScale }
        .alert("Changes could not be saved", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(saveError ?? "")
        }
    }

    // MARK: Preview

    private var previewPane: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    TransparencyGrid()
                    if let image = creator.image {
                        Image(decorative: image, scale: displayScale)
                            .resizable()
                            .scaledToFit()
                            .padding(24)
                            .accessibilityLabel("Preview of \(creator.item.displayName)")
                    }
                    if let error = creator.renderError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .padding(8)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if creator.isRendering {
                        ProgressView().controlSize(.small).padding(12)
                    }
                }
                .onAppear { creator.displayWidth = geometry.size.width - 48 }
                .onChange(of: geometry.size.width) { creator.displayWidth = $1 - 48 }
            }
            if creator.frameTotal > 1 {
                Divider()
                HStack(spacing: 12) {
                    Text("Frame")
                    Slider(
                        value: Binding(
                            get: { Double(creator.frameIndex) },
                            set: { creator.frameIndex = Int($0.rounded()) }),
                        in: 0...Double(creator.frameTotal - 1), step: 1)
                    Text("\(creator.frameIndex + 1) of \(creator.frameTotal)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 72, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: Controls

    private var controls: some View {
        Form {
            Section("Transform") {
                HStack(spacing: 8) {
                    Button("Rotate Left", systemImage: "rotate.left") { creator.rotate(clockwise: false) }
                    Button("Rotate Right", systemImage: "rotate.right") { creator.rotate(clockwise: true) }
                    Toggle(isOn: $creator.recipe.flipHorizontal) {
                        Label("Flip Horizontally", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .toggleStyle(.button)
                }
                .labelStyle(.iconOnly)
                .help("Rotate or mirror")
                LabeledContent("Rotation", value: "\(creator.recipe.rotationDegrees)°")
                Toggle("Crop", isOn: $creator.cropEnabled)
                if let crop = creator.recipe.crop {
                    cropField("X", crop.x, \.x)
                    cropField("Y", crop.y, \.y)
                    cropField("Width", crop.width, \.width)
                    cropField("Height", crop.height, \.height)
                }
            }
            Section("Color") {
                colorSlider("Brightness", $creator.recipe.brightness)
                colorSlider("Contrast", $creator.recipe.contrast)
                colorSlider("Saturation", $creator.recipe.saturation)
            }
            Section {
                Picker("Background", selection: $creator.recipe.backgroundRemoval) {
                    Text("Original").tag(BackgroundRemovalMode.none)
                    Text("Edge").tag(BackgroundRemovalMode.edge)
                    Text("AI Fast").tag(BackgroundRemovalMode.aiFast)
                    Text("AI Quality").tag(BackgroundRemovalMode.aiQuality)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } header: {
                Text("Background")
            } footer: {
                Text("AI modes use Apple Vision on this Mac. The preview masks only the frame shown.")
                    .foregroundStyle(.secondary)
            }
            if creator.canUseSprite {
                Section {
                    Toggle("Play as Sprite Sheet", isOn: $creator.spriteEnabled)
                    if creator.spriteEnabled {
                        Stepper("Columns: \(creator.columns)", value: $creator.columns, in: 1...CreatorModel.maxSpriteCells)
                        Stepper("Rows: \(creator.rows)", value: $creator.rows, in: 1...CreatorModel.maxSpriteCells)
                        Stepper("Frames: \(creator.spriteFrames)", value: $creator.spriteFrames, in: 1...(creator.columns * creator.rows))
                        LabeledContent("Frame Duration") {
                            TextField("Frame Duration", value: $creator.frameDurationMs, format: .number)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 72)
                            Text("ms").foregroundStyle(.secondary)
                        }
                        Picker("Playback", selection: $creator.playbackMode) {
                            Text("Loop").tag(SpritePlaybackMode.loop)
                            Text("Once").tag(SpritePlaybackMode.once)
                            Text("Ping-Pong").tag(SpritePlaybackMode.pingPong)
                        }
                    }
                } header: {
                    Text("Sprite Sheet")
                } footer: {
                    Text("Frames read left to right, top to bottom.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func cropField(_ title: String, _ value: Double, _ field: WritableKeyPath<CropRect, Double>) -> some View {
        LabeledContent(title) {
            TextField(title, value: Binding(get: { value }, set: { creator.setCrop(field, $0) }), format: .number)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
            Text("px").foregroundStyle(.secondary)
        }
    }

    private func colorSlider(_ title: String, _ value: Binding<Double>) -> some View {
        LabeledContent {
            Slider(value: value, in: 0...2, step: 0.05)
                .accessibilityValue("\(Int((value.wrappedValue * 100).rounded())) percent")
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(width: 128)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(creator.item.displayName).font(.headline).lineLimit(1)
            Text("\(creator.item.formatLabel) · \(creator.item.sizeLabel)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            Button("Reset Edits") { creator.resetEdits() }
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(!creator.hasChanges || isSaving)
        }
        .padding(16)
    }

    private func save() {
        isSaving = true
        Task {
            do {
                try await model.save(creator.changes)
                dismiss()
            } catch {
                saveError = AppModel.message(for: error)
            }
            isSaving = false
        }
    }
}

/// The checkerboard image editors use to show where pixels are transparent.
private struct TransparencyGrid: View {
    var body: some View {
        Canvas { context, size in
            let cell = 8.0
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .controlBackgroundColor)))
            for row in 0..<Int((size.height / cell).rounded(.up)) {
                for column in 0..<Int((size.width / cell).rounded(.up)) where (row + column).isMultiple(of: 2) {
                    let rect = CGRect(x: Double(column) * cell, y: Double(row) * cell, width: cell, height: cell)
                    context.fill(Path(rect), with: .color(.secondary.opacity(0.12)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
