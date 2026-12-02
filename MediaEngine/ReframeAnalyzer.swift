import Foundation
import AVFoundation
import Vision
import CoreGraphics

// MARK: - Automatic reframing (U5, 2026-10-31)
//
// When footage is cropped to a different shape (landscape footage in a 9:16 short, a portrait recording in a 16:9
// video), the crop follows the subject instead of staying in the centre. Frames are sampled (display orientation) and
// Apple Vision finds faces, then upper bodies, then the visually salient region. The path is cleaned of outliers,
// smoothed, held still inside a small dead zone, and turned into position keyframes that never let the crop leave the
// picture. Analysis only reads the source; the keyframes are an ordinary, undoable clip edit.

public enum ReframeSubject: String, Codable, Sendable { case face, person, salient, none }

public struct ReframePath: Equatable, Codable, Sendable {
    public let sourceStart: MediaTime
    public let duration: MediaTime
    /// Seconds between samples.
    public let step: Double
    /// Subject centre per sample, normalised 0…1 with the origin at the bottom left (Core Image / Vision convention).
    public let centers: [CGPoint]
    public let subjects: [ReframeSubject]
    /// Display (oriented) aspect of the source frames, width / height.
    public let aspect: Double
    public var coverage: Double { subjects.isEmpty ? 0 : Double(subjects.filter { $0 != .none }.count) / Double(subjects.count) }
    public init(sourceStart: MediaTime, duration: MediaTime, step: Double, centers: [CGPoint], subjects: [ReframeSubject], aspect: Double) {
        self.sourceStart = sourceStart; self.duration = duration; self.step = step; self.centers = centers; self.subjects = subjects; self.aspect = aspect
    }
}

public struct ReframeAnalysisRecord: Equatable, Sendable {
    public let path: ReframePath
    public let assetID: UUID
    public let projectID: UUID
    public init(path: ReframePath, assetID: UUID, projectID: UUID) { self.path = path; self.assetID = assetID; self.projectID = projectID }
}

public enum ReframeAnalyzer {
    public static let maximumSeconds = 20 * 60.0
    public static let smoothingRange = 0.3...3.0

    public static func analyze(url: URL, sourceStart: MediaTime, duration: MediaTime, samplesPerSecond: Double = 4,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> ReframePath {
        guard url.isFileURL, duration > .zero, sourceStart >= .zero, (1...15).contains(samplesPerSecond) else { throw MediaEngineError.invalid("리프레임할 구간을 확인하세요.") }
        guard duration.seconds <= maximumSeconds else { throw MediaEngineError.invalid("자동 리프레임은 한 번에 20분까지 분석합니다. 클립을 나눈 뒤 분석하세요.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else { throw MediaEngineError.unsupported("이 미디어에는 영상 트랙이 없습니다.") }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let tolerance = CMTime(seconds: 0.5 / samplesPerSecond, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        let step = 1 / samplesPerSecond
        let count = max(1, Int((duration.seconds / step).rounded(.down)) + 1)
        var centers: [CGPoint] = [], subjects: [ReframeSubject] = [], aspect = 0.0
        for index in 0..<count {
            try Task.checkCancellation()
            let time = min(sourceStart.seconds + Double(index) * step, sourceStart.seconds + duration.seconds - 0.001)
            guard let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 6000)).image else {
                centers.append(centers.last ?? CGPoint(x: 0.5, y: 0.5)); subjects.append(.none); continue
            }
            if aspect == 0 { aspect = Double(image.width) / Double(max(1, image.height)) }
            let (center, subject) = try locate(in: image)
            centers.append(center); subjects.append(subject)
            if index % 4 == 0 { progress?(Double(index + 1) / Double(count)) }
        }
        guard aspect > 0 else { throw MediaEngineError.failed("영상 프레임을 읽지 못했습니다.") }
        progress?(1)
        return ReframePath(sourceStart: sourceStart, duration: duration, step: step, centers: centers, subjects: subjects, aspect: aspect)
    }

    /// Subject centre of one display-oriented frame: faces, then upper bodies, then the salient region.
    public static func locate(in image: CGImage) throws -> (CGPoint, ReframeSubject) {
        // Objectness saliency boxes distinct things tightly; attention saliency is biased to the centre of the frame and
        // is only the last resort.
        let faces = VNDetectFaceRectanglesRequest(), people = VNDetectHumanRectanglesRequest()
        let objects = VNGenerateObjectnessBasedSaliencyImageRequest(), saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([faces, people, objects, saliency])
        func centre(_ boxes: [CGRect]) -> CGPoint? {
            guard let largest = boxes.map({ $0.width * $0.height }).max(), largest > 0 else { return nil }
            // Everyone at least a third the size of the largest: keeps two people talking both in view.
            let kept = boxes.filter { $0.width * $0.height >= largest / 3 }
            let weight = kept.reduce(0) { $0 + $1.width * $1.height }
            return CGPoint(x: kept.reduce(0) { $0 + $1.midX * $1.width * $1.height } / weight, y: kept.reduce(0) { $0 + $1.midY * $1.width * $1.height } / weight)
        }
        if let point = centre((faces.results ?? []).filter { $0.confidence >= 0.5 }.map(\.boundingBox)) { return (point, .face) }
        if let point = centre((people.results ?? []).filter { $0.confidence >= 0.5 }.map(\.boundingBox)) { return (point, .person) }
        if let found = (objects.results?.first as? VNSaliencyImageObservation)?.salientObjects,
           let best = found.filter({ $0.confidence >= 0.2 }).max(by: { $0.confidence * Float($0.boundingBox.width * $0.boundingBox.height) < $1.confidence * Float($1.boundingBox.width * $1.boundingBox.height) }) {
            return (CGPoint(x: best.boundingBox.midX, y: best.boundingBox.midY), .salient)
        }
        if let found = (saliency.results?.first as? VNSaliencyImageObservation)?.salientObjects, let point = centre(found.filter { $0.confidence >= 0.2 }.map(\.boundingBox)) { return (point, .salient) }
        return (CGPoint(x: 0.5, y: 0.5), .none)
    }

    /// Outliers removed (median of 5), gaps held, Gaussian smoothing (σ = `smoothing` s) and a dead zone.
    public static func smoothed(_ path: ReframePath, smoothing: Double, deadZone: Double = 0.03) -> [CGPoint] {
        guard !path.centers.isEmpty else { return [] }
        var points = path.centers
        // Hold the last known position over frames without a subject (start from the first known one).
        if let firstKnown = path.subjects.firstIndex(where: { $0 != .none }) {
            for i in 0..<firstKnown { points[i] = path.centers[firstKnown] }
            for i in firstKnown..<points.count where path.subjects[i] == .none { points[i] = points[i - 1] }
        }
        func median(_ values: [CGFloat]) -> CGFloat { values.sorted()[values.count / 2] }
        let n = points.count
        let medianed = (0..<n).map { i -> CGPoint in
            let window = Array(points[max(0, i - 2)...min(n - 1, i + 2)])
            return CGPoint(x: median(window.map(\.x)), y: median(window.map(\.y)))
        }
        let sigma = max(0.05, min(smoothingRange.upperBound, smoothing)) / path.step
        let radius = Int((3 * sigma).rounded(.up))
        let weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        var smooth = (0..<n).map { i -> CGPoint in
            var x = 0.0, y = 0.0, total = 0.0
            for (k, w) in weights.enumerated() {
                let j = min(n - 1, max(0, i + k - radius))
                x += Double(medianed[j].x) * w; y += Double(medianed[j].y) * w; total += w
            }
            return CGPoint(x: x / total, y: y / total)
        }
        // Dead zone: the crop moves only by how far the subject goes beyond it, so small sways do not shake the frame.
        func follow(_ held: CGFloat, _ target: CGFloat) -> CGFloat {
            let difference = target - held
            return abs(difference) > deadZone ? held + difference - (difference > 0 ? deadZone : -deadZone) : held
        }
        var held = smooth[0]
        for i in 0..<n {
            held = CGPoint(x: follow(held.x, smooth[i].x), y: follow(held.y, smooth[i].y))
            smooth[i] = held
        }
        return smooth
    }

    /// Crop offset (canvas pixels, Core Image axes) that puts `centre` in the middle of a filled canvas, clamped so the
    /// picture always covers the canvas.
    public static func offset(for centre: CGPoint, aspect: Double, canvas: CGSize) -> CGPoint {
        let scaledWidth = max(Double(canvas.width), Double(canvas.height) * aspect)
        let scaledHeight = max(Double(canvas.height), Double(canvas.width) / aspect)
        let limitX = max(0, (scaledWidth - Double(canvas.width)) / 2), limitY = max(0, (scaledHeight - Double(canvas.height)) / 2)
        let x = (0.5 - Double(centre.x)) * scaledWidth, y = (0.5 - Double(centre.y)) * scaledHeight
        return CGPoint(x: min(limitX, max(-limitX, x)), y: min(limitY, max(-limitY, y)))
    }

    /// Base transform and keyframes (one per sample inside the clip) for `clip` on a `canvas`-sized sequence.
    public static func keyframes(for clip: Clip, path: ReframePath, canvas: CGSize, smoothing: Double) -> (base: ClipTransform, keyframes: [TransformKeyframe]) {
        let smooth = smoothed(path, smoothing: smoothing)
        let rate = clip.playbackRate ?? PlaybackRate()
        var base = clip.transform; base.fill = true; base.scale = 1; base.rotation = 0
        var frames: [TransformKeyframe] = []
        for (index, point) in smooth.enumerated() {
            let source = path.sourceStart.seconds + Double(index) * path.step
            let local = (source - clip.sourceStart.seconds) / rate.multiplier
            guard local >= 0, local <= clip.duration.seconds else { continue }
            var transform = base
            let o = offset(for: point, aspect: path.aspect, canvas: canvas)
            transform.x = Double(o.x); transform.y = Double(o.y)
            if frames.isEmpty { base.x = transform.x; base.y = transform.y }
            let time = MediaTime(seconds: local)
            if local > 0, frames.last.map({ $0.time < time }) ?? true {
                frames.append(TransformKeyframe(time: time, transform: transform, volume: clip.volume, interpolation: .linear))
            } else if frames.isEmpty { continue }
        }
        // Drop keyframes that repeat their predecessor (held still in the dead zone).
        var compact: [TransformKeyframe] = []
        for (index, frame) in frames.enumerated() {
            let previous = compact.last?.transform ?? base
            let next = index + 1 < frames.count ? frames[index + 1].transform : nil
            if frame.transform == previous, next == previous || next == nil { continue }
            compact.append(frame)
        }
        return (base, compact)
    }
}
