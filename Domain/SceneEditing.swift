import Foundation

/// A scene analysis of one media file's source range, bound to the project that requested it. Because it is
/// expressed in source time it stays valid after the clip is split, trimmed or moved.
public struct SceneAnalysisRecord: Equatable, Sendable {
    public let result: SceneDetectionResult
    public let assetID: UUID
    public let projectID: UUID
    public init(result: SceneDetectionResult, assetID: UUID, projectID: UUID) {
        self.result = result; self.assetID = assetID; self.projectID = projectID
    }
}

/// A detected shot change mapped onto a clip on the timeline.
public struct SceneSplitPoint: Identifiable, Equatable, Sendable {
    public let id: Int
    public let sourceTime: MediaTime
    /// First output frame that shows the new shot.
    public let timelineTime: MediaTime
    public let score: Double
    public let kind: SceneCut.Kind
}

public enum SceneEditing {
    /// Points this close to a clip edge are not offered (a split there would leave a sliver).
    public static let edgeMargin = MediaTime(1, 10)

    public static func points(_ record: SceneAnalysisRecord, clip: Clip, frameRate: FrameRate) -> [SceneSplitPoint] {
        guard clip.assetID == record.assetID, clip.title == nil else { return [] }
        let rate = clip.playbackRate ?? PlaybackRate()
        let sourceEnd = clip.sourceStart + clip.sourceDuration
        return record.result.cuts.compactMap { cut -> SceneSplitPoint? in
            guard cut.sourceTime > clip.sourceStart, cut.sourceTime < sourceEnd else { return nil }
            let mapped = clip.start + rate.timelineDuration(for: cut.sourceTime - clip.sourceStart)
            guard let aligned = try? TimelineCutting.frameBoundary(mapped, rate: frameRate, up: true),
                  aligned >= clip.start + edgeMargin, aligned <= clip.end - edgeMargin else { return nil }
            return SceneSplitPoint(id: cut.id, sourceTime: cut.sourceTime, timelineTime: aligned, score: cut.score, kind: cut.kind)
        }
    }

    /// One split per point, latest first: the left part keeps the clip's identity, so every split addresses it.
    public static func splitCommands(trackID: UUID, clip: Clip, points: [SceneSplitPoint]) -> [EditCommand] {
        Array(Set(points.map(\.timelineTime))).sorted(by: >).filter { $0 > clip.start && $0 < clip.end }
            .map { .split(trackID: trackID, clipID: clip.id, at: $0) }
    }

    /// Markers named “장면 n” for points that do not already have a marker at the same time.
    public static func addingMarkers(to sequence: Sequence, points: [SceneSplitPoint], namePrefix: String = "장면") -> Sequence {
        var result = sequence
        let existing = Set((sequence.markers ?? []).map(\.time))
        let fresh = points.map(\.timelineTime).filter { !existing.contains($0) }.sorted()
        guard !fresh.isEmpty else { return sequence }
        let offset = (sequence.markers ?? []).filter { $0.name.hasPrefix(namePrefix + " ") }.count
        result.markers = ((sequence.markers ?? []) + fresh.enumerated().map { TimelineMarker(time: $0.element, name: "\(namePrefix) \(offset + $0.offset + 1)") })
            .sorted { $0.time < $1.time }
        return result
    }
}
