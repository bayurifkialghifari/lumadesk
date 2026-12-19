import CoreGraphics
import IOSurface

/// Overlay frames as IOSurfaces: Core Animation shares a surface with WindowServer as it is,
/// while a `CGImage` as layer contents is copied into Core Animation's own memory and both
/// copies stay alive for as long as the animation runs.
public enum FrameSurface {
    /// The pixels of `image`, unchanged, in a BGRA surface tagged with the image's colour space,
    /// so the desktop shows them exactly as it showed the image.
    public static func make(_ image: CGImage) throws -> IOSurface {
        // A BGRA surface needs an RGB space; edited frames come out RGB, but stay safe.
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let surface = IOSurface(properties: [
            .width: image.width,
            .height: image.height,
            .bytesPerElement: 4,
            .pixelFormat: 0x4247_5241,  // 'BGRA'
        ]) else { throw EditRenderingError.renderFailed }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(
            data: surface.baseAddress, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw EditRenderingError.renderFailed }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if let tag = colorSpace.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, tag)
        }
        return surface
    }
}
