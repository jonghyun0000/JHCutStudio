import Foundation

// MARK: - Turning parsed intents into one previewable edit (U4)

public struct NLContext: Sendable {
    public var selectedClipIDs: Set<UUID>
    public var playhead: MediaTime
    public init(selectedClipIDs: Set<UUID> = [], playhead: MediaTime = .zero) { self.selectedClipIDs = selectedClipIDs; self.playhead = playhead }
}

/// Things a request asks for that are not document edits (or need their own review step).
public enum NLAction: Equatable, Sendable {
    case seek(MediaTime)
    case undo
    case redo
    case analyzeSilence
    case findScenes
    case findShorts
}

/// What one step will do, in values the UI can phrase in either language.
public enum NLStepSummary: Equatable, Sendable {
    case remove(start: Double, end: Double)
    case keep(start: Double, end: Double)
    case split(at: Double, clips: Int)
    case marker(at: Double)
    case volume(target: NLTarget, factor: Double, absolute: Bool, clips: Int)
    case mute(target: NLTarget, clips: Int)
    case speed(factor: Double, clip: String)
    case title(text: String, at: Double, duration: Double)
    case fadeIn(seconds: Double, clip: String)
    case fadeOut(seconds: Double, clip: String)
    case fillers(count: Int, seconds: Double)
    case action(NLAction)
}

public struct NLEditPlan: Sendable {
    public let summaries: [NLStepSummary]
    /// The sequence after every document step (nil when the request changes nothing in the document).
    public let sequence: Sequence?
    public let actions: [NLAction]
    let before: Project
    public func matches(_ project: Project) -> Bool { project == before }
}

public enum NLEditPlanner {
    public static func plan(_ intents: [NLIntent], project: Project, context: NLContext) throws -> NLEditPlan {
        guard !intents.isEmpty else { throw ProjectError("이해한 편집이 없습니다.") }
        if intents.count > 1, intents.contains(where: { $0 == .undo || $0 == .redo }) { throw ProjectError("실행취소·재실행은 다른 명령과 함께 쓸 수 없습니다.") }
        try ProjectValidator.validate(project)
        var history = EditorHistory(project: project)
        var summaries: [NLStepSummary] = [], actions: [NLAction] = []
        let rate = project.sequence.frameRate
        func frame(_ seconds: Double) throws -> MediaTime {
            guard seconds.isFinite, seconds >= 0 else { throw ProjectError("시간을 확인하세요.") }
            let frames = (seconds * rate.fps).rounded()
            return rate.time(forFrame: Int64(frames))
        }
        func cut(_ intervals: [(MediaTime, MediaTime)]) throws {
            let duration = history.project.sequence.duration
            let cuts = TimelineCutting.merged(intervals.map { TimelineCut(start: max(.zero, $0.0), end: min(duration, $0.1)) }.filter { $0.end > $0.start })
            guard !cuts.isEmpty else { throw ProjectError("타임라인 안에서 잘라 낼 구간이 없습니다. 시간을 확인하세요.") }
            let sequence = try TimelineCutting.remove(cuts, from: history.project, operation: .range)
            try history.apply(.replaceSequence(sequence))
        }
        func clips(_ target: NLTarget) -> [(Track, Clip)] {
            let all = history.project.sequence.tracks.flatMap { track in track.clips.map { (track, $0) } }.filter { $0.1.title == nil }
            let assets = Dictionary(uniqueKeysWithValues: history.project.assets.map { ($0.id, $0) })
            func audible(_ clip: Clip) -> Bool { clip.assetID.flatMap { assets[$0] }.map { $0.kind == .audio || $0.hasAudio } ?? false }
            switch target {
            case .selected: return all.filter { context.selectedClipIDs.contains($0.1.id) && audible($0.1) }
            case .music: return all.filter { $0.0.kind == .audio && $0.1.connection == nil && audible($0.1) }
            case .dialogue: return all.filter { ($0.0.kind == .video && audible($0.1)) || ($0.0.kind == .audio && $0.1.connection != nil) }
            case .all: return all.filter { audible($0.1) }
            }
        }
        func onlyClip(first: Bool) -> (Track, Clip)? {
            let selected = history.project.sequence.tracks.flatMap { track in track.clips.map { (track, $0) } }.filter { context.selectedClipIDs.contains($0.1.id) && $0.1.title == nil }
            if selected.count == 1 { return selected[0] }
            guard let main = history.project.sequence.tracks.first(where: { $0.kind == .video }), !main.clips.isEmpty else { return nil }
            let ordered = main.clips.sorted { $0.start < $1.start }
            return (main, first ? ordered.first! : ordered.last!)
        }
        for intent in intents {
            let duration = history.project.sequence.duration
            switch intent {
            case .trimStart(let seconds):
                guard seconds > 0, try frame(seconds) < duration else { throw ProjectError("앞에서 자를 길이가 전체 길이보다 짧아야 합니다.") }
                try cut([(.zero, try frame(seconds))]); summaries.append(.remove(start: 0, end: try frame(seconds).seconds))
            case .trimEnd(let seconds):
                guard seconds > 0, try frame(seconds) < duration else { throw ProjectError("끝에서 자를 길이가 전체 길이보다 짧아야 합니다.") }
                let start = duration - (try frame(seconds))
                try cut([(start, duration)]); summaries.append(.remove(start: start.seconds, end: duration.seconds))
            case .cutRange(let a, let b):
                let start = try frame(a)
                let end: MediaTime
                if let b { end = try frame(b) } else { end = duration }
                guard start < end, start < duration else { throw ProjectError("자를 구간의 시작이 끝보다 앞서고 타임라인 안에 있어야 합니다.") }
                try cut([(start, min(end, duration))]); summaries.append(.remove(start: start.seconds, end: min(end, duration).seconds))
            case .keepRange(let a, let b):
                let start = try frame(a), end = min(try frame(b), duration)
                guard start < end else { throw ProjectError("남길 구간을 확인하세요.") }
                try cut([(.zero, start), (end, duration)]); summaries.append(.keep(start: start.seconds, end: end.seconds))
            case .keepStart(let seconds):
                let end = min(try frame(seconds), duration)
                guard end > .zero else { throw ProjectError("남길 길이를 확인하세요.") }
                try cut([(end, duration)]); summaries.append(.keep(start: 0, end: end.seconds))
            case .keepEnd(let seconds):
                let length = min(try frame(seconds), duration)
                guard length > .zero else { throw ProjectError("남길 길이를 확인하세요.") }
                try cut([(.zero, duration - length)]); summaries.append(.keep(start: (duration - length).seconds, end: duration.seconds))
            case .split(let at):
                let time = try at.map(frame) ?? context.playhead
                var targets: [(Track, Clip)] = []
                for track in history.project.sequence.tracks where !track.isLocked {
                    for clip in track.clips where clip.start < time && clip.end > time && clip.connection == nil {
                        let wanted = context.selectedClipIDs.isEmpty ? track.kind == .video : context.selectedClipIDs.contains(clip.id)
                        if wanted { targets.append((track, clip)) }
                    }
                }
                guard !targets.isEmpty else { throw ProjectError("그 위치에서 나눌 클립이 없습니다. 메인 영상 클립 위의 시간을 지정하세요.") }
                for (track, clip) in targets { try history.apply(.split(trackID: track.id, clipID: clip.id, at: time)) }
                summaries.append(.split(at: time.seconds, clips: targets.count))
            case .marker(let at, let name):
                let time = try at.map(frame) ?? context.playhead
                guard time <= duration else { throw ProjectError("마커 위치가 타임라인 밖입니다.") }
                var sequence = history.project.sequence
                sequence.markers = ((sequence.markers ?? []) + [TimelineMarker(time: time, name: name ?? "마커 \((sequence.markers?.count ?? 0) + 1)")]).sorted { $0.time < $1.time }
                try history.apply(.replaceSequence(sequence)); summaries.append(.marker(at: time.seconds))
            case .volume(let target, let factor, let absolute):
                guard factor.isFinite, factor >= 0 else { throw ProjectError("음량 값을 확인하세요.") }
                let found = clips(target)
                guard !found.isEmpty else { throw ProjectError(target == .selected ? "음량을 바꿀 클립을 먼저 선택하세요." : "음량을 바꿀 대상 클립이 없습니다.") }
                for (track, clip) in found where !track.isLocked {
                    var value = clip; value.volume = min(4, max(0, absolute ? factor : clip.volume * factor))
                    try history.apply(.updateClip(trackID: track.id, clip: value))
                }
                summaries.append(.volume(target: target, factor: factor, absolute: absolute, clips: found.count))
            case .mute(let target):
                let found = clips(target)
                guard !found.isEmpty else { throw ProjectError(target == .selected ? "소리를 끌 클립을 먼저 선택하세요." : "소리를 끌 대상 클립이 없습니다.") }
                for (track, clip) in found where !track.isLocked { var value = clip; value.volume = 0; try history.apply(.updateClip(trackID: track.id, clip: value)) }
                summaries.append(.mute(target: target, clips: found.count))
            case .speed(let factor):
                guard SpeedRampPlan.speedRange.contains(factor) else { throw ProjectError("속도는 0.25배~4배 사이로 정하세요.") }
                guard let (track, clip) = onlyClip(first: true), context.selectedClipIDs.contains(clip.id) || history.project.sequence.tracks.first(where: { $0.kind == .video })?.clips.count == 1 else {
                    throw ProjectError("속도를 바꿀 클립 하나를 먼저 선택하세요.")
                }
                try history.apply(.setRate(trackID: track.id, clipID: clip.id, rate: SpeedRampPlan.rate(factor)))
                summaries.append(.speed(factor: SpeedRampPlan.rate(factor).multiplier, clip: clip.name))
            case .title(let text, let at, let seconds):
                let start = try at.map(frame) ?? context.playhead
                let length = try frame(min(max(seconds, 0.5), 60))
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty, text.count <= 200 else { throw ProjectError("넣을 문구를 따옴표 안에 적어 주세요.") }
                var sequence = history.project.sequence
                var style = TitleSizing.title(for: TitlePreset.builtIns[0], width: sequence.width, height: sequence.height); style.text = text
                var clip = Clip(name: "제목", start: start, duration: length, title: style); clip.captionRole = .title
                if let index = sequence.tracks.firstIndex(where: { $0.kind == .title && !$0.isLocked && !$0.clips.contains { $0.start < start + length && $0.end > start } }) {
                    sequence.tracks[index].clips.append(clip); sequence.tracks[index].clips.sort { $0.start < $1.start }
                } else {
                    sequence.tracks.append(Track(name: "제목", kind: .title, clips: [clip]))
                }
                try history.apply(.replaceSequence(sequence)); summaries.append(.title(text: text, at: start.seconds, duration: length.seconds))
            case .fadeIn(let seconds), .fadeOut(let seconds):
                let isIn: Bool; if case .fadeIn = intent { isIn = true } else { isIn = false }
                guard let (track, clip) = onlyClip(first: isIn) else { throw ProjectError("페이드를 넣을 클립이 없습니다.") }
                let length = min(try frame(max(seconds, 1 / rate.fps)), clip.duration)
                var value = clip
                if isIn { value.fadeIn = length; value.audioFadeIn = length } else { value.fadeOut = length; value.audioFadeOut = length }
                try history.apply(.updateClip(trackID: track.id, clip: value))
                summaries.append(isIn ? .fadeIn(seconds: length.seconds, clip: clip.name) : .fadeOut(seconds: length.seconds, clip: clip.name))
            case .removeFillers:
                let ids = TranscriptEditing.fillerCandidates(in: TranscriptEditing.sentences(in: history.project))
                guard !ids.isEmpty else { summaries.append(.fillers(count: 0, seconds: 0)); continue }
                let plan = try TranscriptEditing.makePlan(project: history.project, selected: Set(ids), mode: .removeSelected)
                try history.apply(.replaceSequence(try plan.applying(to: history.project)))
                summaries.append(.fillers(count: plan.removedSentenceIDs.count, seconds: plan.removedDuration.seconds))
            case .removeSilence: actions.append(.analyzeSilence); summaries.append(.action(.analyzeSilence))
            case .findScenes: actions.append(.findScenes); summaries.append(.action(.findScenes))
            case .findShorts: actions.append(.findShorts); summaries.append(.action(.findShorts))
            case .seek(let seconds): let time = min(try frame(seconds), duration); actions.append(.seek(time)); summaries.append(.action(.seek(time)))
            case .seekToEnd: actions.append(.seek(duration)); summaries.append(.action(.seek(duration)))
            case .undo: actions.append(.undo); summaries.append(.action(.undo))
            case .redo: actions.append(.redo); summaries.append(.action(.redo))
            }
        }
        let sequence = history.project.sequence == project.sequence ? nil : history.project.sequence
        if let sequence { var candidate = project; candidate.sequence = sequence; try ProjectValidator.validate(candidate) }
        return NLEditPlan(summaries: summaries, sequence: sequence, actions: actions, before: project)
    }
}
