import Foundation

public struct TranscriptWordID: Hashable, Sendable {
    public let sentenceID: UUID
    public let index: Int
    public init(sentenceID: UUID, index: Int) { self.sentenceID = sentenceID; self.index = index }
}

public struct TranscriptWord: Identifiable, Equatable, Sendable {
    public let id: TranscriptWordID
    public let text: String
    public let start: MediaTime
    public let end: MediaTime
}

/// New clip IDs are assigned by the ripple engine at apply time. Identify each surviving
/// caption piece by its track, family and exact final interval (including already split families).
struct WordCaptionFragment: Hashable, Sendable {
    let trackID: UUID
    let family: UUID
    let start, duration: MediaTime
}

struct WordCaptionEdit: Sendable {
    let text: String
    let words: [CaptionWord]
}

private struct TimedCaptionToken {
    let word: TranscriptWord
    let printedRange: NSRange
}

extension TranscriptEditing {
    public static func words(in project: Project, sentenceID: UUID) -> [TranscriptWord] {
        guard let clip = project.sequence.tracks.lazy.filter({ $0.kind == .title })
            .compactMap({ $0.clips.first { $0.id == sentenceID } }).first,
              CaptionQuery.role(of: clip) == .original else { return [] }
        return tokens(of: clip).map(\.word)
    }

    public static func words(in project: Project) -> [TranscriptWord] {
        CaptionQuery.entries(in: project.sequence, role: .original).flatMap { tokens(of: $0.clip).map(\.word) }
    }

    /// Estimated highlight times must never drive a media edit. Require a complete in-order
    /// text match, allowing only punctuation and whitespace between the measured tokens.
    private static func tokens(of clip: Clip) -> [TimedCaptionToken] {
        guard let timing = clip.wordTiming, let title = clip.title, !timing.words.isEmpty,
              (timing.timeOffset ?? 0).isFinite, (timing.timeScale ?? 1).isFinite,
              (timing.timeScale ?? 1) > 0 else { return [] }
        let text = title.text as NSString
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var cursor = 0, previousStart = -Double.infinity
        var ranges: [NSRange] = []
        for word in timing.words {
            guard !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  word.start.isFinite, word.end.isFinite, word.end > word.start,
                  word.start >= previousStart else { return [] }
            let found = text.range(of: word.text, options: [], range: NSRange(location: cursor, length: text.length - cursor))
            guard found.location != NSNotFound else { return [] }
            let gap = text.substring(with: NSRange(location: cursor, length: found.location - cursor))
            guard gap.unicodeScalars.allSatisfy(separators.contains) else { return [] }
            ranges.append(found)
            cursor = NSMaxRange(found)
            previousStart = word.start
        }
        guard text.substring(from: cursor).unicodeScalars.allSatisfy(separators.contains) else { return [] }
        var result: [TimedCaptionToken] = []
        for (i, raw) in timing.words.enumerated() {
            let begin = timing.localTime(ofReference: raw.start), finish = timing.localTime(ofReference: raw.end)
            guard begin.isFinite, finish.isFinite else { return [] }
            let lo = max(0, begin), hi = min(clip.duration.seconds, finish)
            guard hi > lo else { continue } // already trimmed away
            guard hi < Double(Int64.max) / 60_000,
                  let start = try? clip.start.adding(MediaTime(seconds: lo)),
                  let end = try? clip.start.adding(MediaTime(seconds: hi)), end > start else { return [] }
            let first = i == 0 ? 0 : ranges[i].location
            let last = i + 1 == ranges.count ? text.length : ranges[i + 1].location
            result.append(TimedCaptionToken(word: TranscriptWord(id: TranscriptWordID(sentenceID: clip.id, index: i),
                text: raw.text, start: start, end: min(clip.end, end)), printedRange: NSRange(location: first, length: last - first)))
        }
        return result
    }

    public static func makeWordPlan(project: Project, selected: Set<TranscriptWordID>, mode: TranscriptCutMode) throws -> TranscriptCutPlan {
        try ProjectValidator.validate(project)
        let entries = CaptionQuery.entries(in: project.sequence, role: .original)
        let tokenLists = entries.map { tokens(of: $0.clip) }
        guard selected.isSubset(of: Set(tokenLists.flatMap { $0.map(\.word.id) })) else {
            throw ProjectError("선택한 단어에 일치하는 측정 시간이 없습니다. 대본을 다시 확인하세요.")
        }
        let sentenceIDs = Set(selected.map(\.sentenceID))
        if selected.isEmpty { return TranscriptCutPlan(project: project, mode: mode, selected: [], cuts: [], removed: [], shortened: []) }
        var phrases: [TimelineCut] = [], protected: [TimelineCut] = []
        for (entry, list) in zip(entries, tokenLists) {
            if list.isEmpty {
                protected.append(TimelineCut(start: entry.clip.start, end: entry.clip.end))
                continue
            }
            var phrase: TimelineCut?
            for token in list {
                let interval = TimelineCut(start: token.word.start, end: token.word.end)
                if selected.contains(token.word.id) {
                    phrase = TimelineCut(start: phrase?.start ?? interval.start, end: max(phrase?.end ?? interval.end, interval.end))
                } else {
                    if let pending = phrase { phrases.append(pending); phrase = nil }
                    protected.append(interval)
                }
            }
            if let phrase { phrases.append(phrase) }
        }
        let rate = project.sequence.frameRate, duration = project.sequence.duration
        let others = TimelineCutting.merged(protected)
        let selectedRanges = try TimelineCutting.merged(phrases).map { interval -> TimelineCut in
            guard !others.contains(where: { $0.start < interval.end && $0.end > interval.start }) else {
                throw ProjectError("선택한 단어가 다른 단어나 시간이 없는 문장과 겹칩니다. 겹치는 단어를 함께 선택하거나 자막 시간을 확인하세요.")
            }
            // Include full words. Snap only through surrounding empty time. Where two words
            // share a subframe boundary use the measured endpoint, as for sentence cuts.
            let previous = others.last { $0.end <= interval.start }?.end ?? .zero
            let next = others.first { $0.start >= interval.end }?.start ?? duration
            let lo = try TimelineCutting.frameBoundary(interval.start, rate: rate, up: false)
            let hi = try TimelineCutting.frameBoundary(interval.end, rate: rate, up: true)
            return TimelineCut(start: lo >= previous ? lo : interval.start, end: hi <= next ? hi : interval.end)
        }
        let selectedIntervals = TimelineCutting.merged(selectedRanges)
        let full = TimelineCut(start: .zero, end: duration)
        let cuts = mode == .removeSelected ? selectedIntervals : remaining(in: full, removing: selectedIntervals)
        try TimelineCutting.validate(cuts, sequenceDuration: duration)
        guard cuts != [full] else { throw ProjectError("모든 내용을 삭제할 수 없습니다. 적어도 한 구간을 남기세요.") }
        var edits: [WordCaptionFragment: WordCaptionEdit] = [:]
        var shortened: Set<UUID> = [], removed: Set<UUID> = []
        for (entry, list) in zip(entries, tokenLists) {
            let clip = entry.clip
            let interval = TimelineCut(start: clip.start, end: clip.end)
            let kept = remaining(in: interval, removing: cuts)
            if kept == [interval] { continue }
            if kept.isEmpty { removed.insert(clip.id); continue }
            guard !list.isEmpty else {
                throw ProjectError("시간 정보가 없는 자막의 일부를 나눌 수 없습니다. 문장 단위로 편집하세요.")
            }
            shortened.insert(clip.id)
            for part in kept {
                let key = WordCaptionFragment(trackID: entry.track.id, family: clip.lineageID ?? clip.id,
                    start: try TimelineCutting.mapped(part.start, removing: cuts), duration: part.duration)
                let edit = retainedWords(list, text: clip.title!.text, in: part)
                guard edits.updateValue(edit, forKey: key) == nil else {
                    throw ProjectError("단어 편집 후 자막 위치가 중복됩니다. 겹치는 자막을 확인하세요.")
                }
            }
        }
        return TranscriptCutPlan(project: project, mode: mode, selected: sentenceIDs, cuts: cuts,
                                 removed: removed, shortened: shortened, wordEdits: edits)
    }

    private static func retainedWords(_ list: [TimedCaptionToken], text: String, in part: TimelineCut) -> WordCaptionEdit {
        let tokens = list.filter { $0.word.start < part.end && $0.word.end > part.start }
        let words = tokens.map { CaptionWord(text: $0.word.text,
            start: (max(part.start, $0.word.start) - part.start).seconds,
            end: (min(part.end, $0.word.end) - part.start).seconds) }
        let sentence = text as NSString
        let printed = tokens.map { sentence.substring(with: $0.printedRange) }.joined()
        return WordCaptionEdit(text: printed.trimmingCharacters(in: .whitespacesAndNewlines), words: words)
    }

    private static func replaceWords(of clip: inout Clip, with edit: WordCaptionEdit) {
        let automatic = clip.title?.text == clip.captionMetadata?.generatedText
        let linkedAutomatic = clip.title?.text == clip.connection?.generatedText
        clip.title?.text = edit.text
        clip.wordTiming = CaptionWordTiming(words: edit.words)
        if automatic { clip.captionMetadata?.generatedText = edit.text }
        if linkedAutomatic { clip.connection?.generatedText = edit.text }
        clip.captionMetadata?.originalText = edit.text
        clip.captionMetadata?.reviewDigest = nil
    }

    private static func requireTranslationReview(_ clip: inout Clip) {
        clip.captionHidden = true
        clip.wordTiming = nil
        clip.captionMetadata?.reviewDigest = nil
    }

    /// Refine an independent TimelineRange snapshot before building a short. Its clip IDs
    /// survive projection, so even detached translations can be matched to their source.
    /// Untimed originals retain their wording. A partial translation stays hidden for review.
    public static func trimCaptionsForRange(in result: inout Project, original: Project, start: MediaTime, end: MediaTime) throws {
        guard result.id == original.id, result.sequence.id == original.sequence.id,
              start >= .zero, end > start, end <= original.sequence.duration else {
            throw ProjectError("원본과 쇼츠 구간을 확인하세요.")
        }
        let sources = CaptionQuery.entries(in: original.sequence)
        let sourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.clip.id, $0) })
        let expected = Set(sources.filter { $0.clip.start < end && $0.clip.end > start }.map { $0.clip.id })
        var visited = Set<UUID>(), shortened = Set<UUID>(), empty = Set<UUID>()
        var sequence = result.sequence
        for ti in sequence.tracks.indices where sequence.tracks[ti].kind == .title {
            var clips: [Clip] = []
            for var clip in sequence.tracks[ti].clips {
                if let source = sourceByID[clip.id] {
                    let from = source.clip, lo = max(start, from.start), hi = min(end, from.end)
                    guard source.track.id == sequence.tracks[ti].id, hi > lo, clip.start == lo - start,
                          clip.duration == hi - lo, clip.title?.text == from.title?.text, visited.insert(clip.id).inserted else {
                        throw ProjectError("잘라낸 자막 위치가 원본 구간과 일치하지 않습니다.")
                    }
                    // A detached legacy automatic caption may otherwise lose its role.
                    if CaptionQuery.role(of: clip) == nil { clip.captionRole = source.role }
                    if lo != from.start || hi != from.end {
                        if source.role == .original {
                            shortened.insert(clip.id)
                            let measured = tokens(of: from)
                            if !measured.isEmpty, let text = from.title?.text {
                                let edit = retainedWords(measured, text: text, in: TimelineCut(start: lo, end: hi))
                                if edit.words.isEmpty { empty.insert(clip.id); continue }
                                replaceWords(of: &clip, with: edit)
                            } else {
                                clip.wordTiming = nil
                                clip.captionMetadata?.reviewDigest = nil
                            }
                        } else if source.role == .translation {
                            requireTranslationReview(&clip)
                        }
                    }
                }
                clips.append(clip)
            }
            sequence.tracks[ti].clips = clips
        }
        guard visited == expected else { throw ProjectError("잘라낸 자막과 원본 구간이 일치하지 않습니다.") }
        let originals = Dictionary(uniqueKeysWithValues: CaptionQuery.entries(in: sequence, role: .original).map { ($0.clip.id, $0.clip) })
        for ti in sequence.tracks.indices where sequence.tracks[ti].kind == .title {
            sequence.tracks[ti].clips = sequence.tracks[ti].clips.compactMap { existing in
                var clip = existing
                guard CaptionQuery.role(of: clip) == .translation,
                      let previous = sourceByID[clip.id]?.clip else { return clip }
                let reference = previous.captionMetadata?.translationRevision?.sourceCaptionID ?? previous.captionMetadata?.translatedFrom
                let source = reference.flatMap { sourceByID[$0]?.clip } ?? CaptionTranslationTracking.source(for: previous, in: original.sequence)
                guard let source else { requireTranslationReview(&clip); return clip }
                if empty.contains(source.id) { return nil }
                guard let cropped = originals[source.id], !shortened.contains(source.id), clip.duration == previous.duration else {
                    requireTranslationReview(&clip)
                    return clip
                }
                // The independent snapshot drops source-media connections. Carry a previously
                // current revision across that bookkeeping change only when both cues are whole.
                if let language = previous.captionMetadata?.originalLanguage, let revision = previous.captionMetadata?.translationRevision,
                   CaptionTranslationTracking.automaticState(of: previous, source: source, language: language, recipe: nil) == .current {
                    clip.captionMetadata?.translationRevision = CaptionTranslationTracking.revision(for: cropped, language: language, recipe: revision.recipeDigest)
                }
                return clip
            }
        }
        var candidate = result
        candidate.sequence = sequence
        try ProjectValidator.validate(candidate)
        result = candidate
    }

    private static func remaining(in range: TimelineCut, removing cuts: [TimelineCut]) -> [TimelineCut] {
        var cursor = range.start, result: [TimelineCut] = []
        for cut in cuts where cut.end > cursor && cut.start < range.end {
            if cut.start > cursor { result.append(TimelineCut(start: cursor, end: cut.start)) }
            cursor = max(cursor, cut.end)
        }
        if cursor < range.end { result.append(TimelineCut(start: cursor, end: range.end)) }
        return result
    }

    static func applying(_ edits: [WordCaptionFragment: WordCaptionEdit], to sequence: Sequence, in project: Project) throws -> Sequence {
        guard !edits.isEmpty else { return sequence }
        var result = sequence
        var changed: Set<UUID> = [], empty: Set<UUID> = [], consumed: Set<WordCaptionFragment> = []
        for ti in result.tracks.indices where result.tracks[ti].kind == .title {
            var replacements: [Clip] = []
            for var clip in result.tracks[ti].clips {
                let key = WordCaptionFragment(trackID: result.tracks[ti].id, family: clip.lineageID ?? clip.id, start: clip.start, duration: clip.duration)
                if CaptionQuery.role(of: clip) == .original, let edit = edits[key] {
                    guard !result.tracks[ti].isLocked, consumed.insert(key).inserted else {
                        throw ProjectError("단어 편집에 필요한 자막 트랙의 잠금과 겹치는 자막을 확인하세요.")
                    }
                    if edit.words.isEmpty { empty.insert(clip.id); continue }
                    changed.insert(clip.id)
                    replaceWords(of: &clip, with: edit)
                }
                replacements.append(clip)
            }
            result.tracks[ti].clips = replacements
        }
        guard consumed.count == edits.count else { throw ProjectError("연결된 자막의 단어 구간을 확인할 수 없습니다. 편집을 적용하지 않았습니다.") }
        // A detached translation has no media parent for ConnectionEditing to match. Bind it
        // by its original caption family and exact surviving interval, including empty pieces.
        let captionPieces = CaptionQuery.entries(in: sequence, role: .original).map(\.clip)
        let before = Dictionary(uniqueKeysWithValues: project.sequence.tracks.flatMap(\.clips).map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: captionPieces.map { ($0.id, $0) })
        let affected = changed.union(empty)
        let affectedFamilies = Set(captionPieces.filter { affected.contains($0.id) }.map { $0.lineageID ?? $0.id })
        let byFamily = Dictionary(grouping: captionPieces, by: { $0.lineageID ?? $0.id })
        // Preserve translated wording for review, but exclude stale fragments from the export.
        for ti in result.tracks.indices where result.tracks[ti].kind == .title {
            var replacements: [Clip] = []
            for var clip in result.tracks[ti].clips {
                if CaptionQuery.role(of: clip) == .translation,
                   let referenced = clip.captionMetadata?.translationRevision?.sourceCaptionID ?? clip.captionMetadata?.translatedFrom {
                    let family = after[referenced]?.lineageID ?? before[referenced]?.lineageID ?? referenced
                    if affectedFamilies.contains(family) {
                        let matches = (byFamily[family] ?? []).filter { $0.start == clip.start && $0.duration == clip.duration }
                        let original: UUID
                        if let exact = matches.first(where: { $0.id == referenced }) { original = exact.id }
                        else if matches.count == 1 { original = matches[0].id }
                        else if affected.contains(referenced) {
                            throw ProjectError("단어 편집 후 번역의 원문 구간을 확인할 수 없습니다. 번역 자막 시간을 확인하세요.")
                        } else { original = referenced }
                        if affected.contains(original) {
                            guard !result.tracks[ti].isLocked else { throw ProjectError("번역 자막을 갱신하려면 해당 트랙의 잠금을 해제하세요.") }
                            if empty.contains(original) { continue }
                            clip.captionMetadata?.translatedFrom = original
                            clip.captionMetadata?.translationRevision?.sourceCaptionID = original
                            requireTranslationReview(&clip)
                        }
                    }
                }
                replacements.append(clip)
            }
            result.tracks[ti].clips = replacements
        }
        var candidate = project
        candidate.sequence = result
        try ProjectValidator.validate(candidate)
        return result
    }
}
