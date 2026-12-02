import Foundation
import CoreGraphics

// MARK: - Video scopes (U9, 2026-11-01)
//
// Waveform (luma per column), RGB parade, vectorscope (Cb/Cr) and histograms of one rendered frame, on the
// gamma-encoded sRGB values the viewer sees (Rec. 709 luma weights, the video convention). Counts only; the editor
// draws them with a log scale so faint detail stays visible.

public struct ScopeAnalysis: Equatable, Sendable {
    /// Number of picture columns the waveform and parade are binned into.
    public let columns: Int
    /// `columns × 256` luma counts, row-major by level (index = level · columns + column).
    public let waveform: [UInt32]
    /// Red, green, blue planes, each `columns × 256` like `waveform`.
    public let parade: [[UInt32]]
    /// `vectorSize × vectorSize` counts of (Cb, Cr); centre = neutral, x = Cb (blue to the right), y = Cr (red up).
    public let vectorscope: [UInt32]
    public let vectorSize: Int
    /// 256-bin histograms: red, green, blue, luma.
    public let histograms: [[UInt32]]
    public let pixelCount: Int
    /// Share of pixels whose brightest channel is at the top code value (≥ 254 of 255).
    public let clippedHighlights: Double
    /// Share of pixels whose luma is at the bottom (≤ 1 of 255).
    public let crushedShadows: Double
    /// Mean luma 0…1.
    public let meanLuma: Double
    /// Mean chroma distance from neutral, 0…≈0.5.
    public let meanChroma: Double
}

public enum ColorScopes {
    public static let vectorSize = 129

    /// Bins every pixel of `image` (drawn into 8-bit sRGB at most `maximumWidth` wide; transparent pixels skipped).
    public static func analyze(_ image: CGImage, columns requested: Int = 256, maximumWidth: Int = 512) -> ScopeAnalysis {
        let scale = min(1, Double(maximumWidth) / Double(max(1, image.width)))
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        let columns = max(1, min(requested, width))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var waveform = [UInt32](repeating: 0, count: columns * 256)
        var parade = [[UInt32]](repeating: [UInt32](repeating: 0, count: columns * 256), count: 3)
        var vector = [UInt32](repeating: 0, count: vectorSize * vectorSize)
        var histograms = [[UInt32]](repeating: [UInt32](repeating: 0, count: 256), count: 4)
        var count = 0, clipped = 0, crushed = 0
        var lumaSum = 0.0, chromaSum = 0.0
        let half = Double(vectorSize - 1) / 2
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let alpha = Int(pixels[i + 3])
                guard alpha >= 128 else { continue }
                // Un-premultiply.
                let r = min(255, Int(pixels[i]) * 255 / alpha), g = min(255, Int(pixels[i + 1]) * 255 / alpha), b = min(255, Int(pixels[i + 2]) * 255 / alpha)
                let rf = Double(r) / 255, gf = Double(g) / 255, bf = Double(b) / 255
                let luma = 0.2126 * rf + 0.7152 * gf + 0.0722 * bf
                let level = min(255, max(0, Int((luma * 255).rounded())))
                let column = min(columns - 1, x * columns / width)
                // Image row 0 is the top of the picture; scope level 255 is drawn at the top by the viewer.
                waveform[level * columns + column] &+= 1
                parade[0][r * columns + column] &+= 1; parade[1][g * columns + column] &+= 1; parade[2][b * columns + column] &+= 1
                histograms[0][r] &+= 1; histograms[1][g] &+= 1; histograms[2][b] &+= 1; histograms[3][level] &+= 1
                let cb = (bf - luma) / 1.8556, cr = (rf - luma) / 1.5748   // each −0.5…0.5
                let vx = min(vectorSize - 1, max(0, Int((half + cb * 2 * half).rounded())))
                let vy = min(vectorSize - 1, max(0, Int((half + cr * 2 * half).rounded())))
                vector[vy * vectorSize + vx] &+= 1
                if max(r, g, b) >= 254 { clipped += 1 }
                if level <= 1 { crushed += 1 }
                lumaSum += luma; chromaSum += (cb * cb + cr * cr).squareRoot()
                count += 1
            }
        }
        let n = Double(max(1, count))
        return ScopeAnalysis(columns: columns, waveform: waveform, parade: parade, vectorscope: vector, vectorSize: vectorSize, histograms: histograms, pixelCount: count,
                             clippedHighlights: Double(clipped) / n, crushedShadows: Double(crushed) / n, meanLuma: lumaSum / n, meanChroma: chromaSum / n)
    }

    /// A density picture of `counts` (`width × height`, row 0 = level 0) drawn bottom-up, log-scaled, in `color`.
    public static func densityImage(_ counts: [UInt32], width: Int, height: Int, color: (Double, Double, Double), flipped: Bool = true) -> CGImage? {
        guard width > 0, height > 0, counts.count == width * height else { return nil }
        let peak = Double(counts.max() ?? 0)
        guard peak > 0 else { return nil }
        let scale = log1p(peak)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for level in 0..<height {
            let row = flipped ? height - 1 - level : level
            for x in 0..<width {
                let value = Double(counts[level * width + x])
                guard value > 0 else { continue }
                let v = min(1, 0.18 + 0.82 * log1p(value) / scale)
                let o = (row * width + x) * 4
                rgba[o] = UInt8(min(255, 255 * v * color.0)); rgba[o + 1] = UInt8(min(255, 255 * v * color.1)); rgba[o + 2] = UInt8(min(255, 255 * v * color.2)); rgba[o + 3] = UInt8(255 * v)
            }
        }
        return image(rgba, width: width, height: height)
    }

    /// The vectorscope with each point tinted by the hue it stands for.
    public static func vectorImage(_ analysis: ScopeAnalysis) -> CGImage? {
        let size = analysis.vectorSize
        let peak = Double(analysis.vectorscope.max() ?? 0)
        guard peak > 0 else { return nil }
        let scale = log1p(peak), half = Double(size - 1) / 2
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        for vy in 0..<size {
            for vx in 0..<size {
                let value = Double(analysis.vectorscope[vy * size + vx])
                guard value > 0 else { continue }
                let cb = (Double(vx) - half) / (2 * half), cr = (Double(vy) - half) / (2 * half)
                // Colour of that chroma at mid luma (Rec. 709 inverse), brightened for visibility.
                let y = 0.6
                let r = y + 1.5748 * cr, b = y + 1.8556 * cb, g = (y - 0.2126 * r - 0.0722 * b) / 0.7152
                let v = min(1, 0.25 + 0.75 * log1p(value) / scale)
                let row = size - 1 - vy
                let o = (row * size + vx) * 4
                rgba[o] = UInt8(255 * v * min(1, max(0.25, r))); rgba[o + 1] = UInt8(255 * v * min(1, max(0.25, g))); rgba[o + 2] = UInt8(255 * v * min(1, max(0.25, b))); rgba[o + 3] = UInt8(255 * v)
            }
        }
        return image(rgba, width: size, height: size)
    }

    static func image(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        // Straight (non-premultiplied) values: colours are already scaled by their own alpha above.
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
