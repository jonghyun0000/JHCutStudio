import Foundation

/// A proposed removal, expressed in both source-media and sequence time. No media is rewritten.
public struct SilenceRemovalCut: Identifiable, Equatable, Sendable {
    public let id: Int
    public let sourceStart: MediaTime
    public let sourceEnd: MediaTime
    public let timelineStart: MediaTime
    public let timelineEnd: MediaTime
    public var duration: MediaTime { timelineEnd - timelineStart }
}

/// A preview is bound to the complete document it inspected. Applying stale or foreign IDs fails
/// before any live mutation. All tracks lose the same sequence intervals, preserving synchronization.
public struct SilenceRemovalPlan: Sendable {
    public let cuts: [SilenceRemovalCut]
    public let clipID: UUID
    public let padding: MediaTime
    private let before: Project
    public var removedDuration: MediaTime { cuts.reduce(.zero) { $0 + $1.duration } }
    public var resultingDuration: MediaTime { before.sequence.duration - removedDuration }
    public func matches(_ project: Project) -> Bool { project == before }
    public func removedDuration(selectedCutIDs: Set<Int>) -> MediaTime {
        cuts.filter { selectedCutIDs.contains($0.id) }.reduce(.zero) { $0 + $1.duration }
    }
    fileprivate init(project: Project, clipID: UUID, padding: MediaTime, cuts: [SilenceRemovalCut]) {
        before = project; self.clipID = clipID; self.padding = padding; self.cuts = cuts
    }

    public func applying(to project: Project, selectedCutIDs: Set<Int>) throws -> Sequence {
        guard matches(project) else { throw ProjectError("무음 분석 후 프로젝트가 변경되었습니다. 다시 분석하세요.") }
        guard selectedCutIDs.isSubset(of: Set(cuts.map(\.id))) else { throw ProjectError("현재 무음 후보에 없는 구간이 선택되었습니다. 다시 분석하세요.") }
        let chosen = cuts.filter { selectedCutIDs.contains($0.id) }
        guard !chosen.isEmpty else { return project.sequence }
        return try SilenceRemoval.removing(chosen, from: project)
    }
}

public enum SilenceRemoval {
    public static let maximumCuts = 500
    /// Padding is measured in original audio seconds; minimum removal is in sequence seconds.
    /// Boundaries snap inward to output frames, so snapping never consumes an extra speech frame.
    public static func makePlan(project: Project, clipID: UUID, analysis: AudioAnalysisResult,
                                padding: MediaTime = MediaTime(seconds: 0.15),
                                minimumRemoval: MediaTime = MediaTime(seconds: 0.1)) throws -> SilenceRemovalPlan {
        try ProjectValidator.validate(project)
        guard padding >= .zero, padding <= MediaTime(seconds: 5), minimumRemoval > .zero,
              minimumRemoval <= MediaTime(seconds: 60) else { throw ProjectError("무음 여백은 0~5초, 최소 삭제 길이는 0초 초과~60초여야 합니다.") }
        guard let clip = project.sequence.tracks.flatMap(\.clips).first(where: { $0.id == clipID }),
              let assetID = clip.assetID, let asset = project.assets.first(where: { $0.id == assetID }),
              asset.kind == .audio || asset.kind == .video && asset.hasAudio else { throw ProjectError("소리가 있는 영상 또는 오디오 클립을 선택하세요.") }
        let sourceEnd = try clip.sourceStart.adding(clip.sourceDuration)
        // AudioAnalysis records decoder times at 1/60000 second; accept only that quantization.
        let tolerance = 1.0 / 60_000 + 1e-10
        guard abs(analysis.sourceStart.seconds - clip.sourceStart.seconds) <= tolerance,
              abs(analysis.duration.seconds - clip.sourceDuration.seconds) <= tolerance,
              analysis.sampleRate.isFinite, analysis.sampleRate > 0, analysis.channelCount > 0,
              analysis.frameCount > 0, analysis.decodedDuration.isFinite, analysis.decodedDuration > 0,
              analysis.silenceRegions.count <= 100_000 else { throw ProjectError("무음 분석 범위가 현재 선택 클립과 일치하지 않습니다. 다시 분석하세요.") }
        let rate = clip.playbackRate ?? PlaybackRate()
        var raw: [(MediaTime, MediaTime)] = []
        for region in analysis.silenceRegions {
            let end = try region.start.adding(region.duration)
            guard region.duration > .zero, region.start.seconds + tolerance >= clip.sourceStart.seconds,
                  end.seconds <= sourceEnd.seconds + tolerance else { throw ProjectError("무음 후보가 분석한 원본 범위를 벗어났습니다.") }
            let begin = max(clip.sourceStart, region.start), finish = min(sourceEnd, end)
            if finish > begin { raw.append((begin, finish)) }
        }
        raw.sort { $0.0 < $1.0 }
        var merged: [(MediaTime, MediaTime)] = []
        for interval in raw {
            if let last = merged.last, interval.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, interval.1)
            } else { merged.append(interval) }
        }
        var cuts: [SilenceRemovalCut] = []
        for interval in merged {
            let sourceBegin = try interval.0.adding(padding), sourceFinish = try interval.1.subtracting(padding)
            guard sourceFinish > sourceBegin else { continue }
            let begin = try clip.start.adding(sourceBegin.subtracting(clip.sourceStart).scaled(numerator: rate.denominator, denominator: rate.numerator))
            let finish = try clip.start.adding(sourceFinish.subtracting(clip.sourceStart).scaled(numerator: rate.denominator, denominator: rate.numerator))
            let alignedBegin = try frameBoundary(begin, rate: project.sequence.frameRate, up: true)
            let alignedFinish = try frameBoundary(finish, rate: project.sequence.frameRate, up: false)
            guard alignedFinish > alignedBegin, try alignedFinish.subtracting(alignedBegin) >= minimumRemoval else { continue }
            guard cuts.count < maximumCuts else { throw ProjectError("무음 삭제 후보가 500개를 초과합니다. 먼저 클립을 나누어 분석하세요.") }
            let boundedSourceBegin = try clip.sourceStart.adding(alignedBegin.subtracting(clip.start).scaled(numerator: rate.numerator, denominator: rate.denominator))
            let boundedSourceEnd = try clip.sourceStart.adding(alignedFinish.subtracting(clip.start).scaled(numerator: rate.numerator, denominator: rate.denominator))
            cuts.append(SilenceRemovalCut(id: cuts.count, sourceStart: boundedSourceBegin, sourceEnd: boundedSourceEnd,
                                         timelineStart: alignedBegin, timelineEnd: alignedFinish))
        }
        return SilenceRemovalPlan(project: project, clipID: clipID, padding: padding, cuts: cuts)
    }

    private static func frameBoundary(_ time: MediaTime, rate: FrameRate, up: Bool) throws -> MediaTime {
        let frames = try time.scaled(numerator: rate.numerator, denominator: rate.denominator)
        guard frames >= .zero else { throw ProjectError("무음 삭제 시각은 0 이상이어야 합니다.") }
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

    fileprivate static func removing(_ cuts: [SilenceRemovalCut], from project: Project) throws -> Sequence {
        // Shared with transcript and range cuts; the silence wording of its refusals is unchanged.
        try TimelineCutting.remove(cuts.map { TimelineCut(start: $0.timelineStart, end: $0.timelineEnd) }, from: project, operation: .silence)
    }
}
