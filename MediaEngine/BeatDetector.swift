import Foundation
import AVFoundation

/// Reads a source range (mono, 22.05 kHz, read-only) and finds its beats. Times are absolute source seconds.
public enum BeatDetector {
    public static let maximumSeconds = 30 * 60.0

    public static func analyze(url: URL, sourceStart: MediaTime, duration: MediaTime, tempo forced: Double? = nil,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> BeatAnalysis {
        guard url.isFileURL, sourceStart >= .zero, duration > .zero, duration.seconds <= maximumSeconds else { throw MediaEngineError.invalid("박자를 찾을 구간을 확인하세요(최대 30분).") }
        // Context: an onset on the very first analysed sample cannot be seen as a rise, so up to 0.5 s of real audio
        // before and after the range is analysed too (silence where the file has none) and only beats inside are kept.
        let assetDuration = try await AVURLAsset(url: url).load(.duration).seconds
        let pre = min(0.5, sourceStart.seconds), post = max(0, min(0.5, assetDuration - (sourceStart + duration).seconds))
        let padding = Int((0.25 - min(0.25, pre)) * BeatTracking.analysisRate)
        var samples = [Float](repeating: 0, count: padding)
        samples.reserveCapacity(Int((duration.seconds + pre + post) * BeatTracking.analysisRate) + padding + 1024)
        let contextStart = MediaTime(seconds: sourceStart.seconds - pre)
        _ = try await SourcePCM.read(url: url, sourceStart: contextStart, duration: MediaTime(seconds: duration.seconds + pre + post), sampleRate: BeatTracking.analysisRate, channels: 1) { chunk in
            try Task.checkCancellation()
            let n = chunk.values.count / max(1, chunk.channels)
            for i in 0..<n { samples.append(chunk.values[i * chunk.channels]) }
            progress?(min(0.8, 0.8 * (chunk.start - contextStart.seconds) / max(0.001, duration.seconds + pre + post)))
        }
        guard samples.count - padding > Int(BeatTracking.analysisRate * 4) else { throw MediaEngineError.invalid("박자를 찾으려면 4초 이상의 소리가 필요합니다.") }
        try Task.checkCancellation()
        let origin = contextStart.seconds - Double(padding) / BeatTracking.analysisRate
        let full = BeatTracking.analyze(samples, offset: origin, tempo: forced)
        let end = (sourceStart + duration).seconds
        // A beat found up to 20 ms (the tracker's accuracy) before the range belongs to its first instant.
        let start = sourceStart.seconds
        let beats = full.beats.filter { $0 >= start - 0.02 && $0 < end }.map { max(start, $0) }
        let result = BeatAnalysis(beats: beats, tempo: full.tempo, confidence: full.confidence)
        progress?(1)
        return result
    }
}

/// A beat analysis of one media file's source range, bound to the project that requested it.
public struct BeatAnalysisRecord: Equatable, Sendable {
    public let analysis: BeatAnalysis
    public let assetID: UUID
    public let projectID: UUID
    public let sourceStart: MediaTime
    public let duration: MediaTime
    public init(analysis: BeatAnalysis, assetID: UUID, projectID: UUID, sourceStart: MediaTime, duration: MediaTime) {
        self.analysis = analysis; self.assetID = assetID; self.projectID = projectID; self.sourceStart = sourceStart; self.duration = duration
    }
}

public enum BeatEditing {
    /// Beat times on the timeline for `clip` (frame-aligned, inside the clip), every `every` beats starting at the first.
    public static func timelineBeats(_ record: BeatAnalysisRecord, clip: Clip, frameRate: FrameRate, every: Int = 1) -> [MediaTime] {
        guard clip.assetID == record.assetID, every >= 1 else { return [] }
        let rate = clip.playbackRate ?? PlaybackRate()
        let sourceEnd = clip.sourceStart + clip.sourceDuration
        var result: [MediaTime] = []
        for (index, beat) in record.analysis.beats.enumerated() where index % every == 0 {
            let source = MediaTime(seconds: beat)
            guard source >= clip.sourceStart, source < sourceEnd else { continue }
            let mapped = clip.start + rate.timelineDuration(for: source - clip.sourceStart)
            let frames = (mapped.seconds * frameRate.fps).rounded()
            let aligned = frameRate.time(forFrame: Int64(frames))
            if aligned >= clip.start, aligned < clip.end, result.last.map({ $0 < aligned }) ?? true { result.append(aligned) }
        }
        return result
    }

    /// Markers at `times` that are not already marked, named “prefix n”.
    public static func addingMarkers(to sequence: Sequence, times: [MediaTime], prefix: String) -> Sequence {
        var result = sequence
        let existing = Set((sequence.markers ?? []).map(\.time))
        let fresh = times.filter { !existing.contains($0) && $0 <= sequence.duration }
        guard !fresh.isEmpty else { return sequence }
        let start = (sequence.markers ?? []).filter { $0.name.hasPrefix(prefix + " ") }.count
        result.markers = ((sequence.markers ?? []) + fresh.enumerated().map { TimelineMarker(time: $0.element, name: "\(prefix) \(start + $0.offset + 1)") }).sorted { $0.time < $1.time }
        return result
    }
}
