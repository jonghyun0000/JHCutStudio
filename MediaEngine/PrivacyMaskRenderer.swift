import Foundation
import CoreImage
import CoreGraphics

/// Applies privacy masks to a decoded frame. Masks are stored in oriented, uncropped source coordinates; the frame is
/// processed before stabilisation and orientation, so the region is mapped back into decoded-frame pixels first and the
/// hidden area moves with the picture through every later step (stabilisation, crop, transform, reframing).
enum PrivacyMaskRenderer {
    private static let kernel = CIColorKernel(source: """
        kernel vec4 privacyBlend(__sample original, __sample effect, vec2 center, vec2 halfSize, float feather, float rectangle) {
            vec2 local = (destCoord() - center) / halfSize;
            float radius = rectangle > 0.5 ? max(abs(local.x), abs(local.y)) : length(local);
            float coverage = 1.0 - smoothstep(1.0 - feather, 1.0, radius);
            return mix(original, effect, coverage);
        }
        """)

    /// `orientation` maps the decoded frame to the displayed (oriented) frame, as the compositor uses it.
    static func apply(to raw: CIImage, masks: [PrivacyMask], sourceSeconds: Double, orientation: CGAffineTransform) throws -> CIImage {
        let extent = raw.extent
        guard !extent.isNull, !extent.isInfinite, extent.width > 0, extent.height > 0 else { return raw }
        let oriented = extent.applying(orientation)
        let toSource = orientation.concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
        let toRaw = toSource.inverted()
        var image = raw
        for mask in masks {
            guard let region = mask.region(at: sourceSeconds) else { continue }
            let grow = 1 + mask.padding
            let width = region.width * Double(oriented.width) * grow, height = region.height * Double(oriented.height) * grow
            let rect = CGRect(x: region.centerX * Double(oriented.width) - width / 2, y: region.centerY * Double(oriented.height) - height / 2, width: width, height: height)
            let mapped = rect.applying(toRaw).standardized
            guard mapped.width >= 2, mapped.height >= 2, mapped.intersects(extent) else { continue }
            let side = Double(min(mapped.width, mapped.height))
            let effect: CIImage
            switch mask.effect {
            case .mosaic:
                let block = max(4, side * (0.08 + 0.17 * mask.strength))
                effect = image.clampedToExtent().applyingFilter("CIPixellate", parameters: ["inputCenter": CIVector(x: mapped.midX, y: mapped.midY), "inputScale": block]).cropped(to: extent)
            case .blur:
                effect = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": max(2, side * (0.05 + 0.2 * mask.strength))]).cropped(to: extent)
            case .solid:
                effect = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent)
            }
            guard let blended = kernel?.apply(extent: extent, arguments: [image, effect, CIVector(x: mapped.midX, y: mapped.midY),
                                                                         CIVector(x: mapped.width / 2, y: mapped.height / 2), 0.15, mask.shape == .rectangle ? 1.0 : 0.0]) else {
                throw MediaEngineError.failed("가림(모자이크) 영역을 적용하지 못했습니다.")
            }
            image = blended.cropped(to: extent)
        }
        return image
    }
}
