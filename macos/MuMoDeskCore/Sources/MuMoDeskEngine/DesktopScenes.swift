import AppKit
import MuMoDeskCore

/// A display in the global top-left coordinates overlays are stored in.
public struct Display: Equatable, Sendable {
    public let name: String
    public let frame: CGRect
    public let isPrimary: Bool

    public init(name: String, frame: CGRect, isPrimary: Bool) {
        self.name = name
        self.frame = frame
        self.isPrimary = isPrimary
    }

    /// The connected displays; the first `NSScreen` holds the menu bar and is the primary one.
    @MainActor
    public static func connected() -> [Display] {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.enumerated().map { index, screen in
            Display(
                name: screen.localizedName,
                frame: CGRect(
                    x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                    width: screen.frame.width, height: screen.frame.height),
                isPrimary: index == 0)
        }
    }
}

public enum DesktopSceneError: Error, Equatable {
    case noDisplay
}

/// Saves the desktop as a scene and lays a scene out again, the way v0.7.0 did
/// (`src-tauri/src/commands/overlays.rs`): positions are stored relative to their display.
public enum DesktopScenes {
    public static func capture(
        _ overlays: [OverlayInstance], displays: [Display]
    ) throws -> [DesktopSceneItem] {
        try overlays.map { overlay in
            guard let display = display(for: overlay, in: displays) else { throw DesktopSceneError.noDisplay }
            return DesktopSceneItem(
                mediaId: overlay.mediaId, monitorName: display.name,
                monitorWidth: display.frame.width, monitorHeight: display.frame.height,
                normalizedX: (overlay.x - display.frame.minX) / display.frame.width,
                normalizedY: (overlay.y - display.frame.minY) / display.frame.height,
                width: overlay.width, opacity: overlay.opacity, speed: overlay.speed,
                flipHorizontal: overlay.flipHorizontal, removeBackground: overlay.removeBackground,
                isPlaying: overlay.isPlaying, clickThrough: overlay.clickThrough,
                zOrder: overlay.zOrder, isActive: overlay.isActive)
        }
    }

    /// The overlays `scene` asks for on these displays; items keep inside their display.
    /// Reads each item's edited size from the library, so call it off the main thread.
    public static func replacements(
        for scene: DesktopScene, displays: [Display], core: MuMoDeskCore
    ) throws -> [OverlayReplacement] {
        var sizes: [String: CGSize] = [:]
        return try scene.items.map { item in
            guard let display = displays.first(where: { $0.name == item.monitorName }) ?? primary(displays)
            else { throw DesktopSceneError.noDisplay }
            let content = try sizes[item.mediaId]
                ?? OverlaySource.load(core: core, mediaId: item.mediaId).editedSize
            sizes[item.mediaId] = content
            let size = OverlayLayout.size(width: item.width, contentSize: content)
            let frame = display.frame
            return OverlayReplacement(
                mediaId: item.mediaId, monitorId: display.name,
                x: clamp(frame.minX + item.normalizedX * frame.width, frame.minX, frame.width, size.width),
                y: clamp(frame.minY + item.normalizedY * frame.height, frame.minY, frame.height, size.height),
                width: item.width, opacity: item.opacity, speed: item.speed,
                flipHorizontal: item.flipHorizontal, removeBackground: item.removeBackground,
                isPlaying: item.isPlaying, clickThrough: item.clickThrough, zOrder: item.zOrder,
                isActive: item.isActive)
        }
    }

    /// The overlay's saved display, else the one containing its origin, else the primary one.
    static func display(for overlay: OverlayInstance, in displays: [Display]) -> Display? {
        overlay.monitorId.flatMap { name in displays.first { $0.name == name } }
            ?? displays.first {
                overlay.x >= $0.frame.minX && overlay.x < $0.frame.maxX
                    && overlay.y >= $0.frame.minY && overlay.y < $0.frame.maxY
            }
            ?? primary(displays)
    }

    private static func primary(_ displays: [Display]) -> Display? {
        displays.first(where: \.isPrimary) ?? displays.first
    }

    private static func clamp(_ value: Double, _ origin: Double, _ available: Double, _ content: Double) -> Double {
        min(max(value, origin), origin + max(available - content, 0))
    }
}
