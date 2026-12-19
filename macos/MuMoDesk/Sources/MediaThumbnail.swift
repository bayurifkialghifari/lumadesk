import AppKit
import MuMoDeskCore
import MuMoDeskEngine
import SwiftUI

/// The edited first frame of an item; plays the animation while `animates` is on.
struct MediaThumbnail: View {
    let item: MediaItem
    /// The largest box the thumbnail is fitted into, in points; it shrinks to narrower columns.
    let size: CGSize
    var animates = false

    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var poster: CGImage?
    @State private var animation: ([CGImage], PlaybackSchedule)?

    private var plays: Bool { animates && !reduceMotion && item.frameCount > 1 }

    /// Width the content takes once fitted, so frames are decoded no larger than shown.
    private var fittedWidth: Double {
        let aspect = Double(item.width) / Double(max(item.height, 1))
        return min(size.width, size.height * aspect)
    }

    var body: some View {
        ZStack {
            if plays, let animation {
                AnimatedLayer(frames: animation.0, schedule: animation.1)
            } else if let poster {
                Image(decorative: poster, scale: displayScale).resizable().scaledToFit()
            } else if !MediaPreviewer.canDraw(item.assetKind) {
                Image(systemName: item.assetKind == .audio ? "waveform" : "film")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        // The aspect ratio gives the box a height where the container offers only a width.
        .aspectRatio(Double(item.width) / Double(max(item.height, 1)), contentMode: .fit)
        .frame(maxWidth: size.width, maxHeight: size.height)
        // shortcut: posters are re-rendered when a card scrolls back into view (a few ms each);
        // add a cache if large collections scroll slowly.
        .task(id: [item.updatedAt.timeIntervalSince1970, Double(model.editsRevision)]) {
            guard MediaPreviewer.canDraw(item.assetKind), let previewer = model.previewer else { return }
            poster = try? await previewer.poster(
                mediaId: item.id, width: fittedWidth, backingScale: displayScale)
        }
        .task(id: [plays ? 1 : 0, model.editsRevision]) {
            guard plays, let previewer = model.previewer else {
                animation = nil  // frees the frames once the pointer leaves
                return
            }
            animation = try? await previewer.animation(
                mediaId: item.id, width: fittedWidth, backingScale: displayScale)
        }
    }
}

/// Plays frames with the same Core Animation keyframes as the desktop overlays.
private struct AnimatedLayer: NSViewRepresentable {
    let frames: [CGImage]
    let schedule: PlaybackSchedule

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        view.layer?.play(frames: frames, schedule: schedule)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
