import Foundation
import AVFoundation

// MARK: - Scene (shot) detection (U2, 2026-10-31)
//
// Reads every frame of a source range once (read-only), reduces each to a 16×9 luma grid plus luma and chroma
// histograms, and finds shot changes:
// • hard cuts: a frame-to-frame change well above both an absolute threshold and the local typical change,
//   that is the strongest in its neighbourhood and does not return to the previous look (flash suppression);
// • gradual transitions (fades, dissolves): stable frames half a second apart that differ, at a peak of that
//   difference, with no hard cut nearby.
// Results are candidates for the user to review; nothing is cut automatically.

public struct SceneCut: Identifiable, Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case cut, gradual }
    public let id: Int
    /// Presentation time of the first frame of the new shot (absolute source time).
    public let sourceTime: MediaTime
    /// Change strength 0…1 (larger is a clearer change).
    public let score: Double
    public let kind: Kind
}

public struct SceneDetectionOptions: Equatable, Codable, Sendable {
    /// 0 (only very clear cuts) … 1 (also subtle cuts).
    public var sensitivity: Double
    public var minimumShotSeconds: Double
    public var detectsGradual: Bool
    public init(sensitivity: Double = 0.5, minimumShotSeconds: Double = 0.6, detectsGradual: Bool = true) {
        self.sensitivity = sensitivity; self.minimumShotSeconds = minimumShotSeconds; self.detectsGradual = detectsGradual
    }
    /// Measured on real iPhone footage: shot changes 0.37–0.48, changes within a shot ≤ 0.012 (2026-10-31).
    var threshold: Double { 0.40 - 0.28 * min(1, max(0, sensitivity)) }
}

public struct SceneDetectionResult: Equatable, Codable, Sendable {
    public let sourceStart: MediaTime
    public let duration: MediaTime
    public let frameCount: Int
    public let cuts: [SceneCut]
    public let options: SceneDetectionOptions
    public let elapsedSeconds: Double
}

public struct SceneFrameFeature: Sendable {
    public var grid: [Float]      // 16×9 mean luma, 0…255
    public var luma: [Float]      // 16-bin luma histogram, sums to 1
    public var chroma: [Float]    // 6×6 Cb/Cr histogram, sums to 1
    public var meanLuma: Float
    public init(grid: [Float], luma: [Float], chroma: [Float], meanLuma: Float) {
        self.grid = grid; self.luma = luma; self.chroma = chroma; self.meanLuma = meanLuma
    }
}

public enum SceneDetector {
    public static let maximumSeconds = 2 * 3600.0

    public static func analyze(url: URL, sourceStart: MediaTime, duration: MediaTime, options: SceneDetectionOptions = SceneDetectionOptions(),
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> SceneDetectionResult {
        guard url.isFileURL, duration > .zero, sourceStart >= .zero else { throw MediaEngineError.invalid("장면을 찾을 구간을 확인하세요.") }
        guard duration.seconds <= maximumSeconds else { throw MediaEngineError.invalid("장면 감지는 한 번에 2시간까지 분석합니다. 클립을 나눈 뒤 분석하세요.") }
        guard (0...1).contains(options.sensitivity), (0.1...30).contains(options.minimumShotSeconds) else { throw MediaEngineError.invalid("장면 감지 민감도와 최소 장면 길이를 확인하세요.") }
        let began = Date()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaEngineError.unsupported("이 미디어에는 영상 트랙이 없습니다.") }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: sourceStart.cmTime, duration: duration.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaEngineError.failed("영상 디코더를 구성하지 못했습니다.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaEngineError.failed("영상 읽기를 시작하지 못했습니다.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var features: [SceneFrameFeature] = [], times: [Double] = []
        let end = sourceStart.seconds + duration.seconds
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard pts.isFinite, let buffer = CMSampleBufferGetImageBuffer(sample), let feature = feature(of: buffer) else { continue }
            if let last = times.last, pts <= last { continue }
            features.append(feature); times.append(pts)
            if features.count % 30 == 0 { progress?(min(0.99, (pts - sourceStart.seconds) / max(0.001, duration.seconds))) }
            if pts >= end { break }
        }
        guard reader.status != .failed else { throw reader.error ?? MediaEngineError.failed("영상 디코딩이 완료되지 않았습니다.") }
        guard features.count >= 2 else { throw MediaEngineError.invalid("장면을 비교할 프레임이 충분하지 않습니다.") }
        let cuts = detect(features: features, times: times, options: options)
        progress?(1)
        return SceneDetectionResult(sourceStart: sourceStart, duration: duration, frameCount: features.count, cuts: cuts, options: options,
                                    elapsedSeconds: Date().timeIntervalSince(began))
    }

    /// Feature of one 4:2:0 bi-planar frame, sampled sparsely (every 4th luma pixel, every 2nd chroma pair).
    public static func feature(of buffer: CVPixelBuffer) -> SceneFrameFeature? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let cWidth = CVPixelBufferGetWidthOfPlane(buffer, 1), cHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
        guard width >= 16, height >= 9 else { return nil }
        let y = yBase.assumingMemoryBound(to: UInt8.self), c = cBase.assumingMemoryBound(to: UInt8.self)
        var grid = [Float](repeating: 0, count: 144), counts = [Float](repeating: 0, count: 144)
        var luma = [Float](repeating: 0, count: 16), total: Float = 0, sum: Float = 0
        let step = max(1, min(width, height) / 270)   // ~4 for 1080p, 2 for 540p
        var row = 0
        while row < height {
            let gy = min(8, row * 9 / height), line = y.advanced(by: row * yRow)
            var column = 0
            while column < width {
                let value = Float(line[column])
                let cell = gy * 16 + min(15, column * 16 / width)
                grid[cell] += value; counts[cell] += 1
                // Video range 16…235 → 16 bins, soft-binned so a slow brightness drift moves weight smoothly
                // instead of jumping a whole flat area into the next bin.
                let position = min(15, max(0, (value - 16) * 16 / 220 - 0.5))
                let lower = Int(position), upperWeight = position - Float(lower)
                luma[lower] += 1 - upperWeight
                if lower + 1 < 16 { luma[lower + 1] += upperWeight } else { luma[lower] += upperWeight }
                sum += value; total += 1
                column += step
            }
            row += step
        }
        for i in 0..<144 where counts[i] > 0 { grid[i] /= counts[i] }
        for i in 0..<16 { luma[i] /= max(1, total) }
        var chroma = [Float](repeating: 0, count: 36), chromaTotal: Float = 0
        let cStep = max(1, step / 2)
        row = 0
        while row < cHeight {
            let line = c.advanced(by: row * cRow)
            var column = 0
            while column < cWidth {
                let cb = Float(line[column * 2]), cr = Float(line[column * 2 + 1])
                let a = min(5, max(0, (cb - 16) * 6 / 225 - 0.5)), b = min(5, max(0, (cr - 16) * 6 / 225 - 0.5))
                let a0 = Int(a), b0 = Int(b), wa = a - Float(a0), wb = b - Float(b0)
                let a1 = min(5, a0 + 1), b1 = min(5, b0 + 1)
                chroma[a0 * 6 + b0] += (1 - wa) * (1 - wb); chroma[a1 * 6 + b0] += wa * (1 - wb)
                chroma[a0 * 6 + b1] += (1 - wa) * wb; chroma[a1 * 6 + b1] += wa * wb
                chromaTotal += 1
                column += cStep
            }
            row += cStep
        }
        for i in 0..<36 { chroma[i] /= max(1, chromaTotal) }
        return SceneFrameFeature(grid: grid, luma: luma, chroma: chroma, meanLuma: sum / max(1, total))
    }

    /// 0 (identical) … 1 (completely different).
    public static func distance(_ a: SceneFrameFeature, _ b: SceneFrameFeature) -> Double {
        var gridDifference: Float = 0
        for i in 0..<min(a.grid.count, b.grid.count) { gridDifference += abs(a.grid[i] - b.grid[i]) }
        gridDifference /= Float(max(1, a.grid.count)) * 255
        var lumaOverlap: Float = 0, chromaOverlap: Float = 0
        for i in 0..<min(a.luma.count, b.luma.count) { lumaOverlap += min(a.luma[i], b.luma[i]) }
        for i in 0..<min(a.chroma.count, b.chroma.count) { chromaOverlap += min(a.chroma[i], b.chroma[i]) }
        let histogram = 0.5 * Double(1 - lumaOverlap) + 0.5 * Double(1 - chromaOverlap)
        return 0.5 * histogram + 0.5 * min(1, 3 * Double(gridDifference))
    }

    /// Pure detection on precomputed features (absolute source times, ascending).
    public static func detect(features: [SceneFrameFeature], times: [Double], options: SceneDetectionOptions) -> [SceneCut] {
        let n = min(features.count, times.count)
        guard n >= 3 else { return [] }
        let threshold = options.threshold
        let spacing = (zip(times.dropFirst(), times).map { $0 - $1 }.sorted())[max(0, (n - 1) / 2)]
        let fps = spacing > 0 ? 1 / spacing : 30
        var d = [Double](repeating: 0, count: n)
        for i in 1..<n { d[i] = distance(features[i - 1], features[i]) }
        func median(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
        let window = max(4, Int((0.5 * fps).rounded()))
        var candidates: [(index: Int, score: Double, kind: SceneCut.Kind)] = []
        for i in 1..<n {
            guard d[i] >= threshold else { continue }
            let neighbours = (max(1, i - window)..<min(n, i + window + 1)).filter { abs($0 - i) > 1 }.map { d[$0] }
            let local = median(neighbours)
            guard d[i] >= 3 * local + 0.03 else { continue }
            // Strongest change among close frames.
            guard (max(1, i - 2)..<min(n, i + 3)).allSatisfy({ $0 == i || d[$0] < d[i] || ($0 > i && d[$0] == d[i]) }) else { continue }
            // Flash or one-frame glitch: the following frames return to the look before the change.
            if i + 1 < n, distance(features[i - 1], features[i + 1]) < threshold * 0.5 { continue }
            if i + 2 < n, distance(features[i - 1], features[i + 2]) < threshold * 0.5 { continue }
            // …or this is the end of such an excursion: the picture is back to how it was before it.
            if i >= 2, distance(features[i - 2], features[i]) < threshold * 0.5 { continue }
            if i >= 3, distance(features[i - 3], features[i]) < threshold * 0.5 { continue }
            candidates.append((i, d[i], .cut))
        }
        if options.detectsGradual {
            // A gradual transition is a run of changing (or near-black) frames between two stable stretches whose
            // pictures differ. A dip to black inside one shot returns to the same picture and is not reported.
            let floor = max(0.03, 3 * median(Array(d.dropFirst())))
            let settle = max(2, Int((0.2 * fps).rounded()))
            let shortest = max(3, Int((0.15 * fps).rounded())), longest = Int((4 * fps).rounded())
            let nearBlack: Float = 24   // video-range luma; 16 is black
            func active(_ i: Int) -> Bool { d[i] >= floor || features[i].meanLuma < nearBlack }
            var i = 1
            while i < n {
                guard active(i) else { i += 1; continue }
                var end = i
                while end + 1 < n, active(end + 1) { end += 1 }
                defer { i = end + 1 }
                let before = i - 1, after = end + 1
                guard end - i + 1 >= shortest, end - i + 1 <= longest, before - settle >= 0, after + settle < n else { continue }
                // Stable on both sides.
                guard (before - settle...before).allSatisfy({ !active($0) }), (after...after + settle).allSatisfy({ !active($0) }) else { continue }
                guard !candidates.contains(where: { $0.index >= i - settle && $0.index <= end + settle }) else { continue }
                let change = distance(features[before], features[after])
                guard change >= threshold else { continue }
                let darkest = (i...end).min { features[$0].meanLuma < features[$1].meanLuma }!
                let position = features[darkest].meanLuma < nearBlack ? min(n - 1, darkest + 1) : (i + end + 1) / 2
                candidates.append((position, change, .gradual))
            }
        }
        // Keep shots at least `minimumShotSeconds` long, preferring the stronger change.
        var chosen: [(index: Int, score: Double, kind: SceneCut.Kind)] = []
        for candidate in candidates.sorted(by: { $0.score > $1.score }) {
            let t = times[candidate.index]
            guard t - times[0] >= options.minimumShotSeconds * 0.5 else { continue }
            if chosen.contains(where: { abs(times[$0.index] - t) < options.minimumShotSeconds }) { continue }
            chosen.append(candidate)
        }
        return chosen.sorted { $0.index < $1.index }.enumerated().map { offset, value in
            SceneCut(id: offset, sourceTime: MediaTime(seconds: times[value.index]), score: min(1, value.score), kind: value.kind)
        }
    }
}
