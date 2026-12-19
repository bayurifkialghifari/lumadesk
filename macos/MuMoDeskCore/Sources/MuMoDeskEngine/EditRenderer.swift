import CoreGraphics
import CoreImage
import MuMoDeskCore

public enum EditRenderingError: Error {
    case renderFailed
}

extension CIContext {
    /// The one Core Image context of the engine: every context keeps its own Metal queue and
    /// caches, so renderers and mask stores share this one. No colour management, as in v0.7.0.
    static let engine = CIContext(options: [
        .workingColorSpace: NSNull(),
        .cacheIntermediates: false,
    ])
}

/// Applies an edit recipe to one decoded frame on the GPU, in v0.7.0 order:
/// background mask → crop → flip → rotate → brightness → contrast → saturation.
///
/// Colour controls follow the CSS filter formulas v0.7.0 used, applied to sRGB values without
/// colour management, so edited media look identical after the move to native rendering.
public final class EditRenderer: @unchecked Sendable {  // CIContext is thread-safe.
    private let context = CIContext.engine

    public init() {}

    /// - Parameters:
    ///   - frame: the frame as decoded, possibly downscaled from `frameSize`.
    ///   - frameSize: the frame's source size in pixels, the space `recipe.crop` is expressed in.
    ///   - mask: optional foreground mask (white keeps, black clears), stretched over the frame.
    public func render(
        frame: CGImage, frameSize: CGSize, recipe: EditRecipe, mask: CGImage? = nil
    ) throws -> CGImage {
        var image = CIImage(cgImage: frame)
        let extent = image.extent
        if let mask {
            let maskImage = CIImage(cgImage: mask)
            let stretched = maskImage.transformed(by: CGAffineTransform(
                scaleX: extent.width / maskImage.extent.width,
                y: extent.height / maskImage.extent.height))
            image = image.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: stretched,
            ])
        }

        image = image.cropped(to: Self.decodedCrop(recipe.crop, frameSize: frameSize, extent: extent))
        image = image.transformed(by: Self.orientation(recipe))
        image = image.transformed(by: CGAffineTransform(
            translationX: -image.extent.minX, y: -image.extent.minY))
        image = Self.colorControls(image, recipe)

        let output = CGRect(
            x: 0, y: 0,
            width: image.extent.width.rounded(), height: image.extent.height.rounded())
        guard let rendered = context.createCGImage(
            image, from: output, format: .RGBA8,
            colorSpace: frame.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB))
        else { throw EditRenderingError.renderFailed }
        return rendered
    }

    /// The clamped crop mapped into the decoded frame, flipped to Core Image's bottom-left origin
    /// and snapped to whole pixels so no neighbouring row or column bleeds in.
    static func decodedCrop(_ crop: CropRect?, frameSize: CGSize, extent: CGRect) -> CGRect {
        let rect = EditGeometry.cropRect(crop, width: frameSize.width, height: frameSize.height)
        let scaleX = extent.width / max(frameSize.width, 1)
        let scaleY = extent.height / max(frameSize.height, 1)
        let minX = (rect.minX * scaleX).rounded()
        let maxX = max(minX + 1, (rect.maxX * scaleX).rounded())
        let minY = (extent.height - rect.maxY * scaleY).rounded()
        let maxY = max(minY + 1, (extent.height - rect.minY * scaleY).rounded())
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Flip, then rotate clockwise on screen. Only 0/±1 entries, so whole-pixel extents stay whole:
    /// Core Image would widen any fractional translation by a resampled pixel. The result is moved
    /// back to the origin afterwards, which is the same as turning about the centre.
    static func orientation(_ recipe: EditRecipe) -> CGAffineTransform {
        let (cos, sin): (CGFloat, CGFloat) = switch recipe.rotationDegrees {
        case 90: (0, -1)
        case 180: (-1, 0)
        case 270: (0, 1)
        default: (1, 0)
        }
        let flip: CGFloat = recipe.flipHorizontal ? -1 : 1
        return CGAffineTransform(scaleX: flip, y: 1)
            .concatenating(CGAffineTransform(a: cos, b: sin, c: -sin, d: cos, tx: 0, ty: 0))
    }

    static func colorControls(_ image: CIImage, _ recipe: EditRecipe) -> CIImage {
        var image = image
        if recipe.brightness != 1 {
            let b = recipe.brightness
            image = matrix(image, [b, 0, 0], [0, b, 0], [0, 0, b], bias: 0)
        }
        if recipe.contrast != 1 {
            let c = recipe.contrast
            image = matrix(image, [c, 0, 0], [0, c, 0], [0, 0, c], bias: 0.5 - 0.5 * c)
        }
        if recipe.saturation != 1 {
            // CSS saturate(): Rec. 709 luma weights.
            let s = recipe.saturation
            image = matrix(
                image,
                [0.2126 + 0.7874 * s, 0.7152 - 0.7152 * s, 0.0722 - 0.0722 * s],
                [0.2126 - 0.2126 * s, 0.7152 + 0.2848 * s, 0.0722 - 0.0722 * s],
                [0.2126 - 0.2126 * s, 0.7152 - 0.7152 * s, 0.0722 + 0.9278 * s],
                bias: 0)
        }
        return image
    }

    /// One CSS filter step: an RGB matrix, then a clamp to [0, 1] as each CSS filter does.
    private static func matrix(
        _ image: CIImage, _ r: [Double], _ g: [Double], _ b: [Double], bias: Double
    ) -> CIImage {
        image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r[0], y: r[1], z: r[2], w: 0),
                "inputGVector": CIVector(x: g[0], y: g[1], z: g[2], w: 0),
                "inputBVector": CIVector(x: b[0], y: b[1], z: b[2], w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
            ])
            .applyingFilter("CIColorClamp")
    }
}
