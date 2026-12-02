import Foundation
import AVFoundation
import SoundAnalysis

// MARK: - Shorts candidates (U3, 2026-10-31)
//
// Finds stretches of a long clip that could stand alone as a 15–60 s vertical short. Windows start and end on
// sentence boundaries (when captions exist) so a short never begins or ends mid-word. Each window is scored on
// plainly measurable things — how much of it is speech, loudness peaks relative to the rest of the clip,
// laughter/applause/cheering found by Apple's on-device sound classifier, user keywords in the captions, scene
// changes, and how much silence it contains — and every score comes with the reasons behind it.
// “Highlight” quality is a judgement the user makes; these are ranked candidates, nothing is cut automatically.

/// Per-0.5 s measurements of one source range.
public struct ShortsSignals: Equatable, Codable, Sendable {
    public static let step = 0.5
    public let sourceStart: MediaTime
    public let duration: MediaTime
    /// Mean level of each 0.5 s block in dBFS (−120 for digital silence).
    public var loudnessDBFS: [Double]
    /// Largest laughter / applause / cheering confidence (0…1) per 0.5 s block; empty when the classifier was unavailable.
    public var soundEvents: [Double]
    /// Absolute source times of detected scene changes.
    public var sceneChanges: [MediaTime]
    public init(sourceStart: MediaTime, duration: MediaTime, loudnessDBFS: [Double], soundEvents: [Double] = [], sceneChanges: [MediaTime] = []) {
        self.sourceStart = sourceStart; self.duration = duration; self.loudnessDBFS = loudnessDBFS; self.soundEvents = soundEvents; self.sceneChanges = sceneChanges
    }
}

public struct ShortsOptions: Equatable, Codable, Sendable {
    public var targetSeconds: Double
    public var minimumSeconds: Double
    public var maximumSeconds: Double
    public var count: Int
    public var keywords: [String]
    public init(targetSeconds: Double = 30, minimumSeconds: Double = 15, maximumSeconds: Double = 60, count: Int = 5, keywords: [String] = []) {
        self.targetSeconds = targetSeconds; self.minimumSeconds = minimumSeconds; self.maximumSeconds = maximumSeconds; self.count = count; self.keywords = keywords
    }
    public static let targets: [Double] = [15, 30, 45, 60]
}

public enum ShortsReason: Equatable, Codable, Sendable {
    case speech(percent: Int)
    case loudMoments(count: Int)
    case soundEvents(count: Int)
    case keyword(word: String, count: Int)
    case sceneChanges(count: Int)
    case strongOpening
    case quiet(percent: Int)
}

public enum ShortsBoundary { case start, end }

public struct ShortsCandidate: Identifiable, Equatable, Sendable {
    public fileprivate(set) var id: Int
    public let clipID: UUID
    fileprivate let origin: Project
    public fileprivate(set) var timelineStart: MediaTime
    public fileprivate(set) var timelineEnd: MediaTime
    public fileprivate(set) var sourceStart: MediaTime
    public fileprivate(set) var sourceEnd: MediaTime
    public func matches(_ project: Project) -> Bool { origin == project }
    public let score: Double
    public let reasons: [ShortsReason]
    /// First sentence of the window (title suggestion); empty without captions.
    public let firstSentence: String
    public var duration: MediaTime { timelineEnd - timelineStart }
}

/// Signals of one media file's source range, bound to the project that requested them.
public struct ShortsAnalysisRecord: Equatable, Sendable {
    public let signals: ShortsSignals
    public let assetID: UUID
    public let projectID: UUID
    public init(signals: ShortsSignals, assetID: UUID, projectID: UUID) { self.signals = signals; self.assetID = assetID; self.projectID = projectID }
}

public enum ShortsFinder {
    public static let eventLabels: Set<String> = ["laughter", "applause", "cheering", "crowd", "shout", "yell", "whoop", "giggle", "belly_laugh", "chuckle_chortle", "snicker"]

    // MARK: Signals

    public static func analyze(url: URL, sourceStart: MediaTime, duration: MediaTime, includeScenes: Bool = true, includeSoundEvents: Bool = true,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> ShortsSignals {
        guard url.isFileURL, sourceStart >= .zero, duration > .zero else { throw MediaEngineError.invalid("쇼츠 후보를 찾을 구간을 확인하세요.") }
        guard duration.seconds <= SceneDetector.maximumSeconds else { throw MediaEngineError.invalid("쇼츠 후보는 한 번에 2시간까지 분석합니다. 클립을 나눈 뒤 분석하세요.") }
        final class Collector: NSObject, SNResultsObserving, @unchecked Sendable {
            var windows: [(start: Double, end: Double, confidence: Double)] = []
            var failure: Error?
            func request(_ request: SNRequest, didProduce result: SNResult) {
                guard let r = result as? SNClassificationResult else { return }
                let best = r.classifications.filter { ShortsFinder.eventLabels.contains($0.identifier) }.map(\.confidence).max() ?? 0
                windows.append((r.timeRange.start.seconds, (r.timeRange.start + r.timeRange.duration).seconds, best))
            }
            func request(_ request: SNRequest, didFailWithError error: Error) { failure = error }
        }
        let audioWeight = includeScenes ? 0.3 : 1.0
        let blocks = Int((duration.seconds / ShortsSignals.step).rounded(.up))
        var energy = [Double](repeating: 0, count: blocks), counts = [Int](repeating: 0, count: blocks)
        let collector = Collector()
        var analyzer: SNAudioStreamAnalyzer?, format: AVAudioFormat?, classify = includeSoundEvents, position: AVAudioFramePosition = 0
        let asset = AVURLAsset(url: url)
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        if hasAudio {
            _ = try await SourcePCM.read(url: url, sourceStart: sourceStart, duration: duration, sampleRate: 16_000, channels: 1) { chunk in
                try Task.checkCancellation()
                let n = chunk.values.count / max(1, chunk.channels)
                if format == nil {
                    format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: chunk.sampleRate, channels: 1, interleaved: false)
                    if classify, let format {
                        do {
                            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                            request.windowDuration = CMTime(seconds: 1.0, preferredTimescale: 1000)
                            request.overlapFactor = 0.5
                            let made = SNAudioStreamAnalyzer(format: format)
                            try made.add(request, withObserver: collector); analyzer = made
                        } catch { classify = false }
                    }
                }
                guard let format, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, n))) else { return }
                buffer.frameLength = AVAudioFrameCount(n)
                let out = buffer.floatChannelData![0]
                for i in 0..<n {
                    var sum: Float = 0
                    for c in 0..<chunk.channels { sum += chunk.values[i * chunk.channels + c] }
                    let s = sum / Float(chunk.channels); out[i] = s
                    let t = chunk.start - sourceStart.seconds + Double(i) / chunk.sampleRate
                    let b = Int(t / ShortsSignals.step)
                    if b >= 0, b < blocks { energy[b] += Double(s * s); counts[b] += 1 }
                }
                analyzer?.analyze(buffer, atAudioFramePosition: position); position += AVAudioFramePosition(n)
                progress?(min(0.99, audioWeight * (chunk.start - sourceStart.seconds) / max(0.001, duration.seconds)))
            }
            analyzer?.completeAnalysis()
        }
        let loudness = (0..<blocks).map { counts[$0] > 0 && energy[$0] > 0 ? max(-120, 10 * log10(energy[$0] / Double(counts[$0]))) : -120 }
        var events: [Double] = []
        if hasAudio, classify, collector.failure == nil, !collector.windows.isEmpty {
            events = [Double](repeating: 0, count: blocks)
            for window in collector.windows {
                let a = max(0, Int(window.start / ShortsSignals.step)), b = min(blocks, Int((window.end / ShortsSignals.step).rounded(.up)))
                if a < b { for i in a..<b { events[i] = max(events[i], window.confidence) } }
            }
        }
        var scenes: [MediaTime] = []
        if includeScenes {
            let video = try await asset.loadTracks(withMediaType: .video)
            if !video.isEmpty {
                let result = try await SceneDetector.analyze(url: url, sourceStart: sourceStart, duration: duration) { fraction in progress?(audioWeight + (1 - audioWeight) * fraction) }
                scenes = result.cuts.map(\.sourceTime)
            }
        }
        progress?(1)
        return ShortsSignals(sourceStart: sourceStart, duration: duration, loudnessDBFS: loudness, soundEvents: events, sceneChanges: scenes)
    }

    // MARK: Candidates (pure)

    public static func candidates(project: Project, clipID: UUID, signals: ShortsSignals, options: ShortsOptions = ShortsOptions()) throws -> [ShortsCandidate] {
        guard options.minimumSeconds >= 5, options.maximumSeconds <= 180, options.minimumSeconds <= options.targetSeconds,
              options.targetSeconds <= options.maximumSeconds, (1...20).contains(options.count) else { throw ProjectError("쇼츠 길이(최소 ≤ 목표 ≤ 최대, 5~180초)와 후보 수(1~20)를 확인하세요.") }
        guard let clip = project.sequence.tracks.flatMap(\.clips).first(where: { $0.id == clipID }), clip.title == nil else { throw ProjectError("쇼츠 후보는 선택한 영상 클립에서 찾습니다.") }
        let rate = clip.playbackRate ?? PlaybackRate()
        func source(_ timeline: MediaTime) -> MediaTime { clip.sourceStart + rate.sourceDuration(for: timeline - clip.start) }
        // Signals must cover the clip's source range.
        guard signals.sourceStart <= clip.sourceStart, signals.sourceStart + signals.duration >= clip.sourceStart + clip.sourceDuration else {
            throw ProjectError("분석한 범위가 선택 클립과 다릅니다. 다시 분석하세요.")
        }
        guard clip.duration.seconds >= options.minimumSeconds else { throw ProjectError("클립이 최소 쇼츠 길이보다 짧습니다.") }
        let sentences = TranscriptEditing.sentences(in: project).filter { $0.start >= clip.start && $0.end <= clip.end }
        // Window boundaries: sentence starts/ends, else a 1 s grid aligned to the clip.
        var starts: [MediaTime], ends: [MediaTime]
        if sentences.count >= 2 {
            starts = sentences.map(\.start); ends = sentences.map(\.end)
        } else {
            let seconds = Int(clip.duration.seconds)
            starts = (0...seconds).map { clip.start + MediaTime(Int64($0), 1) }.filter { $0 < clip.end }
            ends = starts.dropFirst().map { $0 } + [clip.end]
        }
        // Loudness reference for the whole clip.
        func block(_ timeline: MediaTime) -> Int { Int(((source(timeline) - signals.sourceStart).seconds / ShortsSignals.step).rounded(.down)) }
        let clipBlocks = (max(0, block(clip.start))..<min(signals.loudnessDBFS.count, max(block(clip.start) + 1, block(clip.end)))).map { signals.loudnessDBFS[$0] }
        let sortedLoudness = clipBlocks.sorted()
        let median = sortedLoudness.isEmpty ? -60 : sortedLoudness[sortedLoudness.count / 2]
        let upper = sortedLoudness.isEmpty ? -40 : sortedLoudness[min(sortedLoudness.count - 1, sortedLoudness.count * 9 / 10)]
        let loudLine = max(median + 6, upper)
        let quietLine = -45.0
        let keywords = options.keywords.map { TranscriptEditing.normalized($0) }.filter { !$0.isEmpty }
        var scored: [ShortsCandidate] = []
        var id = 0
        // Stay near the target: 70–150 % of it, inside the user's limits.
        let shortest = max(options.minimumSeconds, options.targetSeconds * 0.7), longest = min(options.maximumSeconds, options.targetSeconds * 1.5)
        for start in starts {
            // The sentence end nearest to the target length, within the limits.
            let viable = ends.filter { $0 > start && ($0 - start).seconds >= shortest - 1e-9 && ($0 - start).seconds <= longest + 1e-9 && $0 <= clip.end }
            guard let end = viable.min(by: { abs(($0 - start).seconds - options.targetSeconds) < abs(($1 - start).seconds - options.targetSeconds) }) else { continue }
            let length = (end - start).seconds
            let a = max(0, block(start)), b = min(signals.loudnessDBFS.count, max(a + 1, block(end)))
            let levels = Array(signals.loudnessDBFS[a..<b])
            let inside = sentences.filter { $0.start >= start && $0.end <= end }
            let speechSeconds = inside.reduce(0.0) { $0 + $1.duration.seconds }
            let speechShare = sentences.isEmpty ? Double(levels.filter { $0 > quietLine }.count) / Double(max(1, levels.count)) : min(1, speechSeconds / length)
            let loudCount = levels.filter { $0 >= loudLine }.count
            let excitement = min(1, Double(loudCount) * ShortsSignals.step / max(1, length * 0.15))
            let quietShare = Double(levels.filter { $0 <= quietLine }.count) / Double(max(1, levels.count))
            let eventBlocks = signals.soundEvents.isEmpty ? [] : Array(signals.soundEvents[min(a, signals.soundEvents.count)..<min(b, signals.soundEvents.count)])
            var eventCount = 0, previous = false
            for value in eventBlocks { let on = value >= 0.5; if on && !previous { eventCount += 1 }; previous = on }
            let eventScore = min(1, Double(eventCount) / 2)
            var keywordCounts: [(String, Int)] = []
            for (index, word) in keywords.enumerated() {
                let count = inside.filter { TranscriptEditing.normalized($0.text).contains(word) }.count
                if count > 0 { keywordCounts.append((options.keywords[index], count)) }
            }
            let keywordScore = min(1, Double(keywordCounts.reduce(0) { $0 + $1.1 }) / 2)
            let sceneCount = signals.sceneChanges.filter { $0 > source(start) && $0 < source(end) }.count
            let sceneScore = min(1, Double(sceneCount) / max(1, length / 10))
            let openingLevels = Array(signals.loudnessDBFS[a..<min(b, a + 6)])
            let strongOpening = !openingLevels.isEmpty && openingLevels.filter { $0 > quietLine }.count * 2 > openingLevels.count && (openingLevels.max() ?? -120) >= median
            let fit = 1 - min(1, abs(length - options.targetSeconds) / options.targetSeconds)
            let score = 0.32 * speechShare + 0.22 * excitement + 0.16 * eventScore + 0.14 * keywordScore + 0.08 * sceneScore + 0.04 * (strongOpening ? 1 : 0) + 0.04 * fit - 0.3 * quietShare
            var reasons: [ShortsReason] = []
            if speechShare >= 0.5 { reasons.append(.speech(percent: Int((speechShare * 100).rounded()))) }
            if loudCount > 0 { reasons.append(.loudMoments(count: loudCount)) }
            if eventCount > 0 { reasons.append(.soundEvents(count: eventCount)) }
            for (word, count) in keywordCounts { reasons.append(.keyword(word: word, count: count)) }
            if sceneCount > 0 { reasons.append(.sceneChanges(count: sceneCount)) }
            if strongOpening { reasons.append(.strongOpening) }
            if quietShare >= 0.2 { reasons.append(.quiet(percent: Int((quietShare * 100).rounded()))) }
            scored.append(ShortsCandidate(id: id, clipID: clip.id, origin: project, timelineStart: start, timelineEnd: end, sourceStart: source(start), sourceEnd: source(end), score: score,
                                          reasons: reasons, firstSentence: inside.first?.text ?? ""))
            id += 1
        }
        // Best first, at most 25 % overlap with an already chosen candidate.
        var chosen: [ShortsCandidate] = []
        for candidate in scored.sorted(by: { $0.score == $1.score ? $0.timelineStart < $1.timelineStart : $0.score > $1.score }) {
            let clash = chosen.contains { other in
                let overlap = min(other.timelineEnd, candidate.timelineEnd) - max(other.timelineStart, candidate.timelineStart)
                return overlap > .zero && overlap.seconds > 0.25 * min(other.duration.seconds, candidate.duration.seconds)
            }
            if !clash { chosen.append(candidate) }
            if chosen.count == options.count { break }
        }
        return chosen.enumerated().map { index, value in
            var ranked = value
            ranked.id = index
            return ranked
        }
    }

    /// The selected measured words must form one phrase within one main-track source clip.
    public static func transcriptCandidate(project: Project, words selection: Set<TranscriptWordID>) throws -> ShortsCandidate {
        let words = TranscriptEditing.words(in: project)
        let picked = words.filter { selection.contains($0.id) }.sorted { $0.start < $1.start }
        guard picked.count == selection.count, let first = picked.first, let end = picked.map(\.end).max() else {
            throw ProjectError("대본에서 시간이 있는 단어를 선택하세요.")
        }
        let overlaps = TranscriptEditing.sentences(in: project).filter { $0.start < end && $0.end > first.start }
        let pickedSentences = Set(selection.map(\.sentenceID))
        guard overlaps.allSatisfy({ pickedSentences.contains($0.id) }),
              !words.contains(where: { $0.start < end && $0.end > first.start && !selection.contains($0.id) }) else {
            throw ProjectError("하나의 쇼츠로 만들 연속된 구절을 선택하세요.")
        }
        let parents = Set(overlaps.compactMap(\.parentClipID))
        let clips = project.sequence.tracks.filter { $0.kind == .video }.flatMap(\.clips).filter { clip in
            clip.start <= first.start && clip.end >= end && (parents.isEmpty || parents == [clip.id]) &&
                project.assets.contains { $0.id == clip.assetID && $0.kind == .video }
        }
        guard clips.count == 1, let clip = clips.first else { throw ProjectError("구절이 한 메인 영상 클립 안에 있어야 합니다.") }
        let rate = project.sequence.frameRate
        let lo = max(clip.start, try TimelineCutting.frameBoundary(first.start, rate: rate, up: false))
        let hi = min(clip.end, try TimelineCutting.frameBoundary(end, rate: rate, up: true))
        let playback = clip.playbackRate ?? PlaybackRate()
        return ShortsCandidate(id: 0, clipID: clip.id, origin: project, timelineStart: lo, timelineEnd: hi,
            sourceStart: clip.sourceStart + playback.sourceDuration(for: lo - clip.start),
            sourceEnd: clip.sourceStart + playback.sourceDuration(for: hi - clip.start),
            score: 0, reasons: [], firstSentence: picked.map(\.text).joined(separator: " "))
    }

    /// Move to the adjacent timeline frame and map both edges back to the same source through the clip's rate.
    public static func nudged(_ candidate: ShortsCandidate, project: Project, boundary: ShortsBoundary, forward: Bool) throws -> ShortsCandidate {
        guard candidate.matches(project), let clip = project.sequence.tracks.lazy.flatMap(\.clips).first(where: { $0.id == candidate.clipID }) else {
            throw ProjectError("쇼츠 후보를 만든 타임라인이 바뀌었습니다. 후보를 다시 선택하세요.")
        }
        let rate = project.sequence.frameRate
        let edge = boundary == .start ? candidate.timelineStart : candidate.timelineEnd
        let grid = try TimelineCutting.frameBoundary(edge, rate: rate, up: forward)
        let next = grid == edge ? try grid.adding(rate.time(forFrame: forward ? 1 : -1)) : grid
        let value = min(clip.end, max(clip.start, next))
        let lo = boundary == .start ? value : candidate.timelineStart
        let hi = boundary == .end ? value : candidate.timelineEnd
        guard value != edge, lo < hi else { throw ProjectError("쇼츠 경계가 영상 범위를 벗어나거나 서로 겹칩니다.") }
        let playback = clip.playbackRate ?? PlaybackRate()
        var result = candidate
        result.timelineStart = lo
        result.timelineEnd = hi
        result.sourceStart = clip.sourceStart + playback.sourceDuration(for: lo - clip.start)
        result.sourceEnd = clip.sourceStart + playback.sourceDuration(for: hi - clip.start)
        return result
    }

    // MARK: Making a short

    /// An independent vertical version of the candidate's range: every track trimmed to the range, new identities,
    /// titles resized for the new canvas, and footage of another shape set to fill the frame (centre crop).
    public static func shortSequence(project: Project, candidate: ShortsCandidate, name: String, width: Int = 1080, height: Int = 1920) throws -> Sequence {
        guard candidate.matches(project) else { throw ProjectError("쇼츠 후보를 만든 타임라인이 바뀌었습니다. 후보를 다시 선택하세요.") }
        guard width > 0, height > 0 else { throw ProjectError("쇼츠 화면 크기를 확인하세요.") }
        var range = try TimelineRange.project(project, start: candidate.timelineStart, end: candidate.timelineEnd)
        try TranscriptEditing.trimCaptionsForRange(in: &range, original: project, start: candidate.timelineStart, end: candidate.timelineEnd)
        var temporary = project; temporary.sequence = range.sequence; temporary.derivedSequences = nil
        var history = EditorHistory(project: temporary)
        try history.apply(.deriveSequence(name: name, width: width, height: height))
        var sequence = history.project.sequence
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        let canvas = Double(width) / Double(height)
        for ti in sequence.tracks.indices where sequence.tracks[ti].kind == .video || sequence.tracks[ti].kind == .overlay {
            for ci in sequence.tracks[ti].clips.indices {
                let clip = sequence.tracks[ti].clips[ci]
                guard clip.title == nil, let asset = clip.assetID.flatMap({ assets[$0] }), asset.width > 0, asset.height > 0, sequence.tracks[ti].kind == .video else { continue }
                let aspect = Double(asset.width) / Double(asset.height)
                if abs(aspect - canvas) > 0.02 { sequence.tracks[ti].clips[ci].transform.fill = true }
            }
        }
        return sequence
    }
}
