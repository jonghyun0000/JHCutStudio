import Foundation

/// One sequence interval to remove from every track. Boundaries are sequence (timeline) times.
public struct TimelineCut: Equatable, Sendable {
    public let start: MediaTime
    public let end: MediaTime
    public var duration: MediaTime { end - start }
    public init(start: MediaTime, end: MediaTime) { self.start = start; self.end = end }
}

/// Shared ripple removal used by silence removal, transcript (text-based) cuts and other range tools.
/// The same intervals are cut from every track so picture, dialogue, music and captions stay in sync;
/// later material moves earlier. Connected children (separated audio, captions, translations) are
/// reconciled once after their parents are final. No media file is rewritten.
public enum TimelineCutting {
    public static let maximumCuts = 500

    /// Wording of the refusals that name the user's operation.
    public struct Operation: Sendable {
        public let transitionRefusal: String
        public let lockedTrackPrefix: String
        public init(transitionRefusal: String, lockedTrackPrefix: String) {
            self.transitionRefusal = transitionRefusal; self.lockedTrackPrefix = lockedTrackPrefix
        }
        public static let silence = Operation(transitionRefusal: "삭제 구간 이후에 전환 효과가 있습니다. 전환을 해제한 뒤 무음을 제거하세요.",
                                              lockedTrackPrefix: "무음 삭제로 이동하거나 잘리는 트랙이 잠겨 있습니다: ")
        public static let transcript = Operation(transitionRefusal: "삭제 구간 이후에 전환 효과가 있습니다. 전환을 해제한 뒤 문장을 삭제하세요.",
                                                 lockedTrackPrefix: "문장 삭제로 이동하거나 잘리는 트랙이 잠겨 있습니다: ")
        public static let range = Operation(transitionRefusal: "삭제 구간 이후에 전환 효과가 있습니다. 전환을 해제한 뒤 구간을 삭제하세요.",
                                            lockedTrackPrefix: "구간 삭제로 이동하거나 잘리는 트랙이 잠겨 있습니다: ")
    }

    /// Sequence time after removing `cuts` (which must be sorted and disjoint). Times inside a cut map to its start.
    public static func mapped(_ time: MediaTime, removing cuts: [TimelineCut]) throws -> MediaTime {
        var removed = MediaTime.zero
        for cut in cuts {
            if time <= cut.start { break }
            removed = try removed.adding(min(time, cut.end).subtracting(cut.start))
        }
        return try time.subtracting(removed)
    }

    /// Checks shape only: sorted, disjoint, nonempty, inside the sequence, within the count limit.
    public static func validate(_ cuts: [TimelineCut], sequenceDuration: MediaTime) throws {
        guard cuts.count <= maximumCuts else { throw ProjectError("삭제 구간이 \(maximumCuts)개를 초과합니다. 범위를 나누어 적용하세요.") }
        var previousEnd: MediaTime?
        for cut in cuts {
            guard cut.start >= .zero, cut.end > cut.start, cut.end <= sequenceDuration else { throw ProjectError("삭제 구간이 타임라인 범위를 벗어났습니다.") }
            if let previousEnd, cut.start < previousEnd { throw ProjectError("삭제 구간이 겹치거나 순서가 맞지 않습니다.") }
            previousEnd = cut.end
        }
    }

    /// Sorts and merges touching or overlapping intervals.
    public static func merged(_ intervals: [TimelineCut]) -> [TimelineCut] {
        var result: [TimelineCut] = []
        for interval in intervals.sorted(by: { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }) where interval.end > interval.start {
            if let last = result.last, interval.start <= last.end {
                result[result.count - 1] = TimelineCut(start: last.start, end: max(last.end, interval.end))
            } else { result.append(interval) }
        }
        return result
    }

    public static func remove(_ cuts: [TimelineCut], from project: Project, operation: Operation = .range) throws -> Sequence {
        let before = project.sequence
        guard !cuts.isEmpty else { return before }
        try validate(cuts, sequenceDuration: before.duration)
        let firstCut = cuts[0].start
        let totalRemoval = cuts.reduce(MediaTime.zero) { $0 + $1.duration }
        guard totalRemoval < before.duration else { throw ProjectError("모든 내용을 삭제할 수 없습니다. 적어도 한 구간을 남기세요.") }
        // The existing transition context references two complete clip families. It cannot be
        // safely shortened by a generic gap removal; keep this unsupported case explicit.
        for track in before.tracks where track.clips.contains(where: { $0.end > firstCut }) {
            if track.transitionContext != nil || track.clips.contains(where: { $0.end > firstCut && ($0.transition != nil || !($0.transitionAudioFades ?? []).isEmpty) }) {
                throw ProjectError(operation.transitionRefusal)
            }
        }
        let oldClips = Dictionary(uniqueKeysWithValues: before.tracks.flatMap(\.clips).map { ($0.id, $0) })
        // Connections must express the same position the user saw during analysis. Do not silently
        // repair inconsistent legacy links as a side effect of an unrelated range operation.
        for clip in oldClips.values where clip.end > firstCut {
            if let link = clip.connection, let parent = oldClips[link.parentID] {
                let rate = parent.playbackRate ?? PlaybackRate()
                let expected = try parent.start.adding(link.sourceStart.subtracting(parent.sourceStart).scaled(numerator: rate.denominator, denominator: rate.numerator))
                let length = try link.sourceDuration.scaled(numerator: rate.denominator, denominator: rate.numerator)
                guard link.sourceStart >= parent.sourceStart,
                      try link.sourceStart.adding(link.sourceDuration) <= parent.sourceStart.adding(parent.sourceDuration),
                      clip.start == expected, clip.duration == length else { throw ProjectError("연결 클립의 위치와 원본 연결 범위가 다릅니다. 연결 상태를 먼저 확인하세요.") }
            }
        }
        func mapped(_ time: MediaTime) throws -> MediaTime { try TimelineCutting.mapped(time, removing: cuts) }
        var after = before
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        for ti in after.tracks.indices {
            var clips: [Clip] = []
            for original in before.tracks[ti].clips {
                // Reconcile linked descendants once after the roots are final. Cutting them here
                // would apply source offsets twice and break separated audio / translated captions.
                if original.connection != nil { clips.append(original); continue }
                var intervals: [(MediaTime, MediaTime)] = [], cursor = original.start
                for cut in cuts {
                    if cut.end <= cursor { continue }
                    if cut.start >= original.end { break }
                    if cut.start > cursor { intervals.append((cursor, min(cut.start, original.end))) }
                    cursor = min(original.end, max(cursor, cut.end))
                    if cursor >= original.end { break }
                }
                if cursor < original.end { intervals.append((cursor, original.end)) }
                let isTrimmed = intervals.count != 1 || intervals.first?.0 != original.start || intervals.first?.1 != original.end
                for (index, interval) in intervals.enumerated() {
                    let start = try mapped(interval.0)
                    if !isTrimmed {
                        var moved = original; moved.start = start; clips.append(moved); continue
                    }
                    let offset = try interval.0.subtracting(original.start)
                    let temporal = original.title == nil && original.assetID.flatMap { assets[$0]?.kind } != .image
                    let rate = original.playbackRate ?? PlaybackRate()
                    let source = temporal ? try original.sourceStart.adding(offset.scaled(numerator: rate.numerator, denominator: rate.denominator)) : .zero
                    var fragment = try ClipTemporalEditor.trimmed(original, newStart: start, newSourceStart: source,
                        newDuration: interval.1.subtracting(interval.0), frameRate: before.frameRate, temporalSource: temporal, animationOffset: offset)
                    fragment.lineageID = original.lineageID ?? original.id
                    if index > 0 { fragment.id = UUID() }
                    clips.append(fragment)
                }
            }
            if clips != before.tracks[ti].clips, before.tracks[ti].isLocked { throw ProjectError(operation.lockedTrackPrefix + before.tracks[ti].name) }
            after.tracks[ti].clips = clips
        }
        after.markers = try before.markers?.compactMap { marker in
            if cuts.contains(where: { marker.time >= $0.start && marker.time < $0.end }) { return nil }
            var shifted = marker; shifted.time = try mapped(marker.time); return shifted
        }
        try ConnectionEditing.reconcile(before: before, after: &after)
        try CaptionTranslationTracking.reconcile(before: before, after: &after)
        try SpeakerEditing.reconcile(before: before, after: &after)
        var candidate = project; candidate.sequence = after
        try ProjectValidator.validate(candidate)
        return after
    }

    /// Frame boundary at or after (`up`) / at or before `time`.
    public static func frameBoundary(_ time: MediaTime, rate: FrameRate, up: Bool) throws -> MediaTime {
        let frames = try time.scaled(numerator: rate.numerator, denominator: rate.denominator)
        guard frames >= .zero else { throw ProjectError("삭제 시각은 0 이상이어야 합니다.") }
        var number = frames.value / Int64(frames.timescale)
        if up, frames.value % Int64(frames.timescale) != 0 {
            let increment = number.addingReportingOverflow(1)
            guard !increment.overflow else { throw TimeArithmeticError.nonRepresentable }
            number = increment.partialValue
        }
        let product = number.multipliedReportingOverflow(by: Int64(rate.denominator))
        guard !product.overflow else { throw TimeArithmeticError.nonRepresentable }
        return MediaTime(product.partialValue, rate.numerator)
    }
}
