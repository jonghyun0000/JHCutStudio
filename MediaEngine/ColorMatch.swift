import Foundation
import AVFoundation
import CoreGraphics

// MARK: - Color match (U9, 2026-11-01)
//
// Matches a clip's look to a reference clip from frames rendered with each clip's current settings. In CIELAB (D65):
// a linear map moves the target's colour distribution (mean and covariance) onto the reference's — the closed-form
// Monge–Kantorovich solution (Pitié & Kokaram 2007), so a cast, saturation and hue-dependent changes are corrected
// together — with its stretch limited to 0.5–3× per axis so a very different scene cannot wash the picture out or
// explode noise. A smooth monotone lightness curve through seven matched percentiles then fixes the tone. Measured on
// re-graded copies of the same footage, the linear map halved the a/b error left by a mean-and-saturation match
// (2026-11-01). The result is baked into a 3D LUT that runs after the clip's other colour settings (an existing LUT is
// folded in), so it is saved, undone and rendered through the existing path. Assumes both clips show similar subjects
// (the usual two-camera case); matching very different scenes moves colours toward the reference's content too.

public struct ColorStatistics: Codable, Equatable, Sendable {
    public static let percentiles = [0.01, 0.05, 0.25, 0.5, 0.75, 0.95, 0.99]
    /// CIELAB L* at `percentiles`.
    public let lightness: [Double]
    public let meanL: Double, meanA: Double, meanB: Double
    /// RMS distance of (a, b) from its mean.
    public let chromaSpread: Double
    public let samples: Int
}

/// CIELAB pixels measured from rendered frames.
public struct ColorSample: Sendable {
    public let lab: [Lab]
    public typealias Lab = (Double, Double, Double)
    public init(lab: [Lab]) { self.lab = lab }

    public var statistics: ColorStatistics {
        let n = Double(max(1, lab.count))
        var sum = (0.0, 0.0, 0.0)
        for v in lab { sum.0 += v.0; sum.1 += v.1; sum.2 += v.2 }
        let mean = (sum.0 / n, sum.1 / n, sum.2 / n)
        let spread = (lab.reduce(0.0) { $0 + ($1.1 - mean.1) * ($1.1 - mean.1) + ($1.2 - mean.2) * ($1.2 - mean.2) } / n).squareRoot()
        let lightness = ColorMatch.percentileValues(lab.map(\.0))
        return ColorStatistics(lightness: lightness, meanL: mean.0, meanA: mean.1, meanB: mean.2, chromaSpread: spread, samples: lab.count)
    }
}

/// What the last match measured (shown in the editor; not saved in the document).
public struct ColorMatchRecord: Equatable, Sendable {
    public let target: ColorStatistics
    public let reference: ColorStatistics
    public let clipID: UUID
    public let referenceID: UUID
    public init(target: ColorStatistics, reference: ColorStatistics, clipID: UUID, referenceID: UUID) {
        self.target = target; self.reference = reference; self.clipID = clipID; self.referenceID = referenceID
    }
}

public struct ColorTransfer: Sendable {
    /// x′ = linear · (x − targetMean) + referenceMean, in CIELAB.
    public let linear: [[Double]]
    public let targetMean: ColorSample.Lab, referenceMean: ColorSample.Lab
    /// Monotone L* curve knots (input after the linear map, output).
    public let knots: [(Double, Double)]
    public let strength: Double

    /// The matched CIELAB colour before strength is applied.
    func mapped(_ v: ColorSample.Lab) -> ColorSample.Lab {
        let d = (v.0 - targetMean.0, v.1 - targetMean.1, v.2 - targetMean.2)
        let l = linear[0][0] * d.0 + linear[0][1] * d.1 + linear[0][2] * d.2 + referenceMean.0
        let a = linear[1][0] * d.0 + linear[1][1] * d.1 + linear[1][2] * d.2 + referenceMean.1
        let b = linear[2][0] * d.0 + linear[2][1] * d.1 + linear[2][2] * d.2 + referenceMean.2
        return (l, a, b)
    }

    /// sRGB (0…1, gamma encoded) → matched sRGB, clamped to 0…1.
    public func apply(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let v = ColorMatch.lab(rgb)
        let m = mapped(v), l = ColorMatch.monotone(knots, m.0)
        let out = ColorMatch.rgb((v.0 + strength * (l - v.0), v.1 + strength * (m.1 - v.1), v.2 + strength * (m.2 - v.2)))
        return (min(1, max(0, out.0)), min(1, max(0, out.1)), min(1, max(0, out.2)))
    }
}

public enum ColorMatch {
    public static let lutSize = 17

    // MARK: Colour space

    static func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    static func encoded(_ c: Double) -> Double { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(max(0, c), 1 / 2.4) - 0.055 }
    static let white = (0.95047, 1.0, 1.08883)
    static func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
    static func fInverse(_ t: Double) -> Double { t > 6.0 / 29 ? t * t * t : (116 * t - 16) * 27 / 24389 }

    /// Gamma-encoded sRGB 0…1 → CIELAB (D65).
    public static func lab(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let r = linear(rgb.0), g = linear(rgb.1), b = linear(rgb.2)
        let x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / white.0
        let y = (0.2126729 * r + 0.7151522 * g + 0.0721750 * b) / white.1
        let z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / white.2
        let fx = f(x), fy = f(y), fz = f(z)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// CIELAB (D65) → gamma-encoded sRGB (not clamped).
    public static func rgb(_ lab: (Double, Double, Double)) -> (Double, Double, Double) {
        let fy = (lab.0 + 16) / 116, fx = fy + lab.1 / 500, fz = fy - lab.2 / 200
        let x = fInverse(fx) * white.0, y = fInverse(fy) * white.1, z = fInverse(fz) * white.2
        let r = 3.2404542 * x - 1.5371385 * y - 0.4985314 * z
        let g = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z
        let b = 0.0556434 * x - 0.2040259 * y + 1.0572252 * z
        return (encoded(r), encoded(g), encoded(b))
    }

    /// CIE76 colour difference.
    public static func deltaE(_ p: (Double, Double, Double), _ q: (Double, Double, Double)) -> Double {
        let a = lab(p), b = lab(q)
        return ((a.0 - b.0) * (a.0 - b.0) + (a.1 - b.1) * (a.1 - b.1) + (a.2 - b.2) * (a.2 - b.2)).squareRoot()
    }

    // MARK: Statistics

    /// Opaque pixels of `image` drawn into 8-bit sRGB at most `maximumWidth` wide (un-premultiplied, 0…1).
    public static func pixels(_ image: CGImage, maximumWidth: Int = 256) -> [(Double, Double, Double)] {
        let scale = min(1, Double(maximumWidth) / Double(max(1, image.width)))
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var result: [(Double, Double, Double)] = []
        result.reserveCapacity(width * height)
        for i in stride(from: 0, to: data.count, by: 4) {
            let alpha = Double(data[i + 3])
            guard alpha >= 128 else { continue }
            result.append((min(1, Double(data[i]) / alpha), min(1, Double(data[i + 1]) / alpha), min(1, Double(data[i + 2]) / alpha)))
        }
        return result
    }

    /// CIELAB pixels of `images` (opaque ones), or nil if too few to measure.
    public static func sample(of images: [CGImage]) -> ColorSample? {
        var result: [ColorSample.Lab] = []
        for image in images { result += pixels(image).map(lab) }
        return result.count >= 64 ? ColorSample(lab: result) : nil
    }

    static func percentileValues(_ values: [Double]) -> [Double] {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return ColorStatistics.percentiles.map { _ in 0 } }
        return ColorStatistics.percentiles.map { q in sorted[min(sorted.count - 1, max(0, Int((q * Double(sorted.count - 1)).rounded())))] }
    }

    // MARK: Transfer

    public static let stretchLimits = 0.5...3.0

    public static func transfer(from target: ColorSample, to reference: ColorSample, strength: Double = 1) -> ColorTransfer {
        let (targetMean, targetCovariance) = meanAndCovariance(target.lab)
        let (referenceMean, referenceCovariance) = meanAndCovariance(reference.lab)
        // Monge–Kantorovich: T = Σt^-½ (Σt^½ Σr Σt^½)^½ Σt^-½, symmetric and positive definite.
        let root = symmetric(targetCovariance) { $0.squareRoot() }, inverseRoot = symmetric(targetCovariance) { $0 > 1e-9 ? 1 / $0.squareRoot() : 0 }
        let inner = symmetric(multiply(multiply(root, referenceCovariance), root)) { $0.squareRoot() }
        let linear = symmetric(multiply(multiply(inverseRoot, inner), inverseRoot)) { min(stretchLimits.upperBound, max(stretchLimits.lowerBound, $0)) }
        let partial = ColorTransfer(linear: linear, targetMean: targetMean, referenceMean: referenceMean, knots: [], strength: 1)
        // Tone: percentile pairs of lightness after the linear map, kept strictly increasing (flat pictures repeat values).
        let after = percentileValues(target.lab.map { partial.mapped($0).0 }), goal = percentileValues(reference.lab.map(\.0))
        var knots: [(Double, Double)] = []
        for (x, y) in zip(after, goal) {
            if let last = knots.last { guard x > last.0 + 0.5 else { continue } }
            knots.append((x, max(knots.last?.1 ?? -.infinity, y)))
        }
        // Gentle slopes only (0.33–3): a narrow target range must not explode noise.
        for i in 1..<max(1, knots.count) {
            let dx = knots[i].0 - knots[i - 1].0, dy = knots[i].1 - knots[i - 1].1, slope = dy / dx
            if slope > 3 { knots[i].1 = knots[i - 1].1 + 3 * dx } else if slope < 0.33 { knots[i].1 = knots[i - 1].1 + 0.33 * dx }
        }
        return ColorTransfer(linear: linear, targetMean: targetMean, referenceMean: referenceMean, knots: knots, strength: min(1, max(0, strength)))
    }

    static func meanAndCovariance(_ x: [ColorSample.Lab]) -> (ColorSample.Lab, [[Double]]) {
        let n = Double(max(1, x.count))
        var mean = (0.0, 0.0, 0.0)
        for v in x { mean.0 += v.0; mean.1 += v.1; mean.2 += v.2 }
        mean = (mean.0 / n, mean.1 / n, mean.2 / n)
        var c = [[Double]](repeating: [0, 0, 0], count: 3)
        for v in x {
            let d = [v.0 - mean.0, v.1 - mean.1, v.2 - mean.2]
            for i in 0..<3 { for j in 0..<3 { c[i][j] += d[i] * d[j] } }
        }
        for i in 0..<3 { for j in 0..<3 { c[i][j] /= n } }
        for i in 0..<3 { c[i][i] += 1e-3 }   // a flat channel stays invertible; the stretch limit bounds the result
        return (mean, c)
    }

    static func multiply(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
        var r = [[Double]](repeating: [0, 0, 0], count: 3)
        for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { r[i][j] += a[i][k] * b[k][j] } } }
        return r
    }

    /// f applied to the eigenvalues of a symmetric 3×3 (Jacobi rotations), symmetrised against rounding.
    static func symmetric(_ matrix: [[Double]], _ f: (Double) -> Double) -> [[Double]] {
        var a = matrix
        for i in 0..<3 { for j in (i + 1)..<3 { let m = (a[i][j] + a[j][i]) / 2; a[i][j] = m; a[j][i] = m } }
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<64 {
            var p = 0, q = 1, big = abs(a[0][1])
            if abs(a[0][2]) > big { p = 0; q = 2; big = abs(a[0][2]) }
            if abs(a[1][2]) > big { p = 1; q = 2; big = abs(a[1][2]) }
            if big < 1e-12 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            for k in 0..<3 { let x = a[k][p], y = a[k][q]; a[k][p] = c * x - s * y; a[k][q] = s * x + c * y }
            for k in 0..<3 { let x = a[p][k], y = a[q][k]; a[p][k] = c * x - s * y; a[q][k] = s * x + c * y }
            for k in 0..<3 { let x = v[k][p], y = v[k][q]; v[k][p] = c * x - s * y; v[k][q] = s * x + c * y }
        }
        var r = [[Double]](repeating: [0, 0, 0], count: 3)
        for e in 0..<3 {
            let w = f(max(0, a[e][e]))
            for i in 0..<3 { for j in 0..<3 { r[i][j] += w * v[i][e] * v[j][e] } }
        }
        return r
    }

    /// Monotone cubic (Fritsch–Carlson) through `knots`, extended linearly with the end slopes, clamped to 0…100.
    static func monotone(_ knots: [(Double, Double)], _ x: Double) -> Double {
        guard knots.count >= 2 else { return min(100, max(0, x + (knots.first.map { $0.1 - $0.0 } ?? 0))) }
        let n = knots.count
        var delta = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) { delta[i] = (knots[i + 1].1 - knots[i].1) / (knots[i + 1].0 - knots[i].0) }
        var m = [Double](repeating: 0, count: n)
        m[0] = delta[0]; m[n - 1] = delta[n - 2]
        for i in 1..<(n - 1) { m[i] = delta[i - 1] * delta[i] <= 0 ? 0 : (delta[i - 1] + delta[i]) / 2 }
        for i in 0..<(n - 1) where delta[i] == 0 { m[i] = 0; m[i + 1] = 0 }
        for i in 0..<(n - 1) where delta[i] != 0 {
            let a = m[i] / delta[i], b = m[i + 1] / delta[i], s = a * a + b * b
            if s > 9 { let t = 3 / s.squareRoot(); m[i] = t * a * delta[i]; m[i + 1] = t * b * delta[i] }
        }
        let y: Double
        if x <= knots[0].0 { y = knots[0].1 + (x - knots[0].0) * m[0] }
        else if x >= knots[n - 1].0 { y = knots[n - 1].1 + (x - knots[n - 1].0) * m[n - 1] }
        else {
            var i = 0
            while i < n - 2, x > knots[i + 1].0 { i += 1 }
            let h = knots[i + 1].0 - knots[i].0, t = (x - knots[i].0) / h
            let t2 = t * t, t3 = t2 * t
            y = (2 * t3 - 3 * t2 + 1) * knots[i].1 + (t3 - 2 * t2 + t) * h * m[i] + (-2 * t3 + 3 * t2) * knots[i + 1].1 + (t3 - t2) * h * m[i + 1]
        }
        return min(100, max(0, y))
    }

    // MARK: LUT

    /// Trilinear lookup in `lut` (sRGB 0…1 in and out).
    public static func lookup(_ lut: CubeLUT, _ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let n = lut.size, top = Double(n - 1)
        func split(_ v: Double) -> (Int, Int, Double) { let p = min(top, max(0, v * top)); let i = min(n - 2, Int(p)); return (i, i + 1, p - Double(i)) }
        let (r0, r1, fr) = split(rgb.0), (g0, g1, fg) = split(rgb.1), (b0, b1, fb) = split(rgb.2)
        func value(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Double { Double(lut.values[((b * n + g) * n + r) * 4 + c]) }
        var out = [0.0, 0.0, 0.0]
        for c in 0..<3 {
            let c00 = value(r0, g0, b0, c) * (1 - fr) + value(r1, g0, b0, c) * fr
            let c10 = value(r0, g1, b0, c) * (1 - fr) + value(r1, g1, b0, c) * fr
            let c01 = value(r0, g0, b1, c) * (1 - fr) + value(r1, g0, b1, c) * fr
            let c11 = value(r0, g1, b1, c) * (1 - fr) + value(r1, g1, b1, c) * fr
            out[c] = (c00 * (1 - fg) + c10 * fg) * (1 - fb) + (c01 * (1 - fg) + c11 * fg) * fb
        }
        return (out[0], out[1], out[2])
    }

    /// The match baked into a LUT; `base` (the clip's current LUT) is applied first so its look is kept.
    public static func lut(_ transfer: ColorTransfer, base: CubeLUT?, name: String, size: Int = lutSize) -> CubeLUT {
        var values: [Float] = []
        values.reserveCapacity(size * size * size * 4)
        let top = Double(size - 1)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            var rgb = (Double(r) / top, Double(g) / top, Double(b) / top)
            if let base { rgb = lookup(base, rgb) }
            let out = transfer.apply(rgb)
            values += [Float(out.0), Float(out.1), Float(out.2), 1]
        } } }
        return CubeLUT(name: name, size: size, values: values)
    }

    // MARK: Frames

    /// `count` frames of `clip` rendered alone with its current settings (transparent outside the picture).
    public static func renderedFrames(project: Project, clip: Clip, documentURL: URL?, count: Int, maximumSize: CGSize = CGSize(width: 480, height: 480)) async throws -> [CGImage] {
        var isolated = project
        var selected = clip; selected.connection = nil; selected.blendMode = nil
        // The clip's colours, not how it fades in or shows through what is below it.
        selected.transition = nil; selected.fadeIn = nil; selected.fadeOut = nil; selected.transform.opacity = 1
        selected.keyframes = selected.keyframes?.map { var key = $0; key.transform.opacity = 1; return key }
        isolated.sequence.tracks = [Track(name: "색 측정", kind: .video, clips: [selected])]
        isolated.derivedSequences = nil
        let plan = try await TimelineRenderer.build(project: isolated, documentURL: documentURL, transparentBackground: true)
        let generator = AVAssetImageGenerator(asset: plan.composition)
        generator.videoComposition = plan.videoComposition
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        let tolerance = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        var images: [CGImage] = []
        let n = max(1, count)
        for i in 0..<n {
            try Task.checkCancellation()
            let local = clip.duration.seconds * (Double(i) + 0.5) / Double(n)
            let (image, _) = try await generator.image(at: CMTime(seconds: clip.start.seconds + local, preferredTimescale: 60_000))
            images.append(image)
        }
        return images
    }
}
