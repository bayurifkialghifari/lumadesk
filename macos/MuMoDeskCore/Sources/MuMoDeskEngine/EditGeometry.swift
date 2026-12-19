import CoreGraphics
import MuMoDeskCore

/// Size math shared by decoding and rendering, matching LumaDesk v0.7.0 exactly.
public enum EditGeometry {
    /// The recipe crop clamped into a frame of `width` × `height` source pixels (top-left origin).
    public static func cropRect(_ crop: CropRect?, width: Double, height: Double) -> CGRect {
        let width = max(width, 1)
        let height = max(height, 1)
        guard let crop else { return CGRect(x: 0, y: 0, width: width, height: height) }
        let x = min(max(crop.x, 0), width - 1)
        let y = min(max(crop.y, 0), height - 1)
        return CGRect(
            x: x, y: y,
            width: min(max(crop.width, 1), width - x),
            height: min(max(crop.height, 1), height - y))
    }

    /// Output size in source pixels after crop and rotation.
    public static func editedSize(recipe: EditRecipe, frameSize: CGSize) -> CGSize {
        let crop = cropRect(recipe.crop, width: frameSize.width, height: frameSize.height)
        return isQuarterTurn(recipe.rotationDegrees)
            ? CGSize(width: crop.height, height: crop.width)
            : crop.size
    }

    /// Crop-aware decode scale (at most 1): enough source pixels that the *cropped* region still
    /// fills `displayWidth` points at `backingScale`, so a tight crop is never blurry and an
    /// uncropped overlay never decodes more pixels than the screen shows.
    public static func decodeScale(
        recipe: EditRecipe, frameSize: CGSize, displayWidth: Double, backingScale: Double
    ) -> CGFloat {
        let edited = editedSize(recipe: recipe, frameSize: frameSize)
        guard edited.width > 0, displayWidth > 0, backingScale > 0 else { return 1 }
        return min(1, (displayWidth * backingScale) / edited.width)
    }

    static func isQuarterTurn(_ degrees: Int16) -> Bool { degrees == 90 || degrees == 270 }
}
