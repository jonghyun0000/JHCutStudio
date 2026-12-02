import Foundation
import AVFoundation
import Vision
import CoreGraphics

/// Finds faces (one track per person) and follows a chosen region, for privacy masks. Reads the source only.
public enum PrivacyAnalyzer {
    public static let maximumSeconds = 20 * 60.0

    static func generator(_ asset: AVAsset, step: Double) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        let tolerance = CMTime(seconds: step / 2, preferredTimescale: 6000)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        return generator
    }

    /// Faces in the range as separate masks (“얼굴 1”, “얼굴 2”, …) in order of first appearance.
    public static func findFaces(url: URL, sourceStart: MediaTime, duration: MediaTime, samplesPerSecond: Double = 10,
                                 namePrefix: String = "얼굴", progress: (@Sendable (Double) -> Void)? = nil) async throws -> [PrivacyMask] {
        guard url.isFileURL, duration > .zero, sourceStart >= .zero, (2...30).contains(samplesPerSecond) else { throw MediaEngineError.invalid("얼굴을 찾을 구간을 확인하세요.") }
        guard duration.seconds <= maximumSeconds else { throw MediaEngineError.invalid("얼굴 찾기는 한 번에 20분까지 분석합니다. 클립을 나눈 뒤 분석하세요.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else { throw MediaEngineError.unsupported("이 미디어에는 영상 트랙이 없습니다.") }
        let step = 1 / samplesPerSecond, images = generator(asset, step: step)
        let count = max(1, Int((duration.seconds / step).rounded(.down)) + 1)
        struct Track { var regions: [PrivacyRegion]; var last: CGRect; var lastTime: Double }
        var tracks: [Track] = []
        for index in 0..<count {
            try Task.checkCancellation()
            let time = min(sourceStart.seconds + Double(index) * step, sourceStart.seconds + duration.seconds - 0.001)
            guard let image = try? await images.image(at: CMTime(seconds: time, preferredTimescale: 6000)).image else { continue }
            let request = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let faces = (request.results ?? []).filter { $0.confidence >= 0.5 && $0.boundingBox.width >= 0.01 }.map(\.boundingBox)
            var taken = Set<Int>()
            for face in faces.sorted(by: { $0.width * $0.height > $1.width * $1.height }) {
                // Best open track: overlapping, or close to where that face was a moment ago.
                var best: (index: Int, score: Double)?
                for (i, track) in tracks.enumerated() where !taken.contains(i) && time - track.lastTime <= 0.6 {
                    let overlap = Double(iou(face, track.last))
                    let distance = Double(hypot(face.midX - track.last.midX, face.midY - track.last.midY)) / Double(max(face.width, face.height, track.last.width, track.last.height))
                    let score = overlap > 0.1 ? 1 + overlap : (distance < 0.8 ? 1 - distance : -1)
                    if score > 0, score > (best?.score ?? 0) { best = (i, score) }
                }
                let region = PrivacyRegion(time: time, centerX: face.midX, centerY: face.midY, width: face.width, height: face.height)
                if let best {
                    tracks[best.index].regions.append(region); tracks[best.index].last = face; tracks[best.index].lastTime = time; taken.insert(best.index)
                } else {
                    tracks.append(Track(regions: [region], last: face, lastTime: time)); taken.insert(tracks.count - 1)
                }
            }
            if index % 5 == 0 { progress?(Double(index + 1) / Double(count)) }
        }
        progress?(1)
        // Rejoin a face that was briefly not detected, then drop one-off detections and smooth each
        // track a little so the mosaic does not jitter.
        let joined = joinTracks(tracks.map(\.regions), step: step)
        let kept = joined.filter { $0.count >= 2 }.map { Track(regions: $0, last: .zero, lastTime: 0) }.sorted { $0.regions[0].time < $1.regions[0].time }
        return kept.enumerated().map { index, track in
            let r = track.regions
            let smooth = r.indices.map { i -> PrivacyRegion in
                let window = r[max(0, i - 1)...min(r.count - 1, i + 1)]
                let n = Double(window.count)
                return PrivacyRegion(time: r[i].time, centerX: window.reduce(0) { $0 + $1.centerX } / n, centerY: window.reduce(0) { $0 + $1.centerY } / n,
                                     width: window.map(\.width).max()!, height: window.map(\.height).max()!)
            }
            return PrivacyMask(name: "\(namePrefix) \(index + 1)", regions: smooth)
        }
    }

    /// Seconds over which a face that stopped being detected is still joined to where it reappears.
    public static let bridgeSeconds = 2.0

    /// A face that turns away or blurs for a moment is not detected, and after 0.6 s its next detection
    /// starts a new track. Each track ends its mask shortly after its last sample, so the face would be
    /// visible in between: on a filmed sequence one person came out as three tracks with
    /// 1.15 s and 0.55 s unmasked. A track that begins within `bridgeSeconds` after another ends, near
    /// where that one was last seen, is joined to it, and the gap is covered by the straight path
    /// between the two at the larger of the two sizes plus 15 %. Tracks that overlap in time are
    /// different faces and are never joined. Over-covering for a moment is the safer error here.
    public static func joinTracks(_ tracks: [[PrivacyRegion]], step: Double, bridgeSeconds: Double = bridgeSeconds) -> [[PrivacyRegion]] {
        var chains: [[PrivacyRegion]] = []
        for track in tracks.filter({ !$0.isEmpty }).sorted(by: { $0[0].time < $1[0].time }) {
            let first = track[0]
            var best: (index: Int, distance: Double)?
            for (index, chain) in chains.enumerated() {
                guard let last = chain.last else { continue }
                let gap = first.time - last.time
                guard gap > 0, gap <= bridgeSeconds + 1e-9 else { continue }
                let size = max(first.width, first.height, last.width, last.height)
                let distance = hypot(first.centerX - last.centerX, first.centerY - last.centerY) / max(size, 1e-6)
                guard distance <= 1.5 else { continue }
                if distance < (best?.distance ?? .infinity) { best = (index, distance) }
            }
            guard let best else { chains.append(track); continue }
            let last = chains[best.index].last!
            let width = min(2, max(last.width, first.width) * 1.15), height = min(2, max(last.height, first.height) * 1.15)
            var bridge: [PrivacyRegion] = []
            var time = last.time + step
            while time < first.time - step / 2 {
                let f = (time - last.time) / (first.time - last.time)
                bridge.append(PrivacyRegion(time: time, centerX: last.centerX + (first.centerX - last.centerX) * f,
                                            centerY: last.centerY + (first.centerY - last.centerY) * f, width: width, height: height))
                time += step
            }
            chains[best.index] += bridge + track
        }
        return chains
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let i = inter.width * inter.height
        return i / (a.width * a.height + b.width * b.height - i)
    }

    /// Follows `initial` (at `at`) forwards to `end` and backwards to `start` with Vision object tracking.
    /// Stops in a direction when the tracker loses the region.
    public static func track(url: URL, region initial: PrivacyRegion, at: MediaTime, start: MediaTime, end: MediaTime, samplesPerSecond: Double = 15,
                             progress: (@Sendable (Double) -> Void)? = nil) async throws -> [PrivacyRegion] {
        guard url.isFileURL, start <= at, at <= end, end - start <= MediaTime(seconds: maximumSeconds), (2...30).contains(samplesPerSecond) else { throw MediaEngineError.invalid("따라갈 구간을 확인하세요.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        let step = 1 / samplesPerSecond, images = generator(asset, step: step)
        let box = CGRect(x: initial.centerX - initial.width / 2, y: initial.centerY - initial.height / 2, width: initial.width, height: initial.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !box.isNull, box.width > 0.005, box.height > 0.005 else { throw MediaEngineError.invalid("따라갈 영역이 화면 밖에 있습니다.") }
        let total = max(1, (end - start).seconds / step)
        var done = 0.0
        func follow(_ times: [Double]) async throws -> [PrivacyRegion] {
            var observation = VNDetectedObjectObservation(boundingBox: box)
            let handler = VNSequenceRequestHandler()
            var result: [PrivacyRegion] = []
            for time in times {
                try Task.checkCancellation()
                guard let image = try? await images.image(at: CMTime(seconds: time, preferredTimescale: 6000)).image else { break }
                let request = VNTrackObjectRequest(detectedObjectObservation: observation)
                request.trackingLevel = .accurate
                try handler.perform([request], on: image)
                guard let next = request.results?.first as? VNDetectedObjectObservation, next.confidence >= 0.3 else { break }
                observation = next
                let b = next.boundingBox
                result.append(PrivacyRegion(time: time, centerX: b.midX, centerY: b.midY, width: b.width, height: b.height))
                done += 1; if Int(done) % 5 == 0 { progress?(min(0.99, done / total)) }
            }
            return result
        }
        let forwardTimes = Array(stride(from: at.seconds + step, through: end.seconds - 0.001, by: step))
        let backwardTimes = Array(stride(from: at.seconds - step, through: start.seconds, by: -step))
        let forward = try await follow(forwardTimes)
        let backward = try await follow(backwardTimes)
        progress?(1)
        let anchor = PrivacyRegion(time: at.seconds, centerX: initial.centerX, centerY: initial.centerY, width: initial.width, height: initial.height)
        return backward.reversed() + [anchor] + forward
    }
}
