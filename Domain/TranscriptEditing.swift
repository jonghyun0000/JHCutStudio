import Foundation

// MARK: - Text-based (transcript) editing
//
// The transcript is the list of original-language captions on the timeline. Deleting sentences removes the
// same timeline intervals from every track (picture, dialogue, music, captions) through `TimelineCutting`,
// exactly like silence removal, so sync is preserved and one Undo restores the edit. Nothing is rewritten.

public struct TranscriptSentence: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let start: MediaTime
    public let end: MediaTime
    public let trackID: UUID
    /// The media clip the caption is connected to (auto captions); nil for free-standing captions (SRT).
    public let parentClipID: UUID?
    public let speaker: String?
    public let language: String?
    public let hidden: Bool
    public var duration: MediaTime { end - start }
}

public enum TranscriptCutMode: String, CaseIterable, Sendable {
    /// Delete the checked sentences (and, optionally, the short pause after each).
    case removeSelected
    /// Keep only the checked sentences; everything else on the timeline is removed.
    case keepSelected
}

public struct TranscriptCutOptions: Equatable, Sendable {
    /// Also delete the pause that follows a deleted sentence when it is at most `maximumPause` long.
    public var includeFollowingPause: Bool
    public var maximumPause: MediaTime
    /// In keep mode, margin kept before and after every kept sentence (never reaching into another sentence).
    public var keepPadding: MediaTime
    public init(includeFollowingPause: Bool = true, maximumPause: MediaTime = MediaTime(seconds: 1), keepPadding: MediaTime = MediaTime(1, 10)) {
        self.includeFollowingPause = includeFollowingPause; self.maximumPause = maximumPause; self.keepPadding = keepPadding
    }
}

/// Bound to the exact document it was computed from; applying it to any other state fails before mutation.
public struct TranscriptCutPlan: Sendable {
    public let cuts: [TimelineCut]
    public let mode: TranscriptCutMode
    public let selectedSentenceIDs: Set<UUID>
    /// Sentences completely inside the removed intervals (their captions and translations disappear).
    public let removedSentenceIDs: Set<UUID>
    /// Sentences that lose only part of their time (overlapping speech); they stay, shortened.
    public let shortenedSentenceIDs: Set<UUID>
    private let wordEdits: [WordCaptionFragment: WordCaptionEdit]
    private let before: Project
    public var removedDuration: MediaTime { cuts.reduce(.zero) { $0 + $1.duration } }
    public var resultingDuration: MediaTime { before.sequence.duration - removedDuration }
    public func matches(_ project: Project) -> Bool { project == before }
    init(project: Project, mode: TranscriptCutMode, selected: Set<UUID>, cuts: [TimelineCut], removed: Set<UUID>, shortened: Set<UUID>, wordEdits: [WordCaptionFragment: WordCaptionEdit] = [:]) {
        self.wordEdits = wordEdits
        before = project; self.mode = mode; selectedSentenceIDs = selected; self.cuts = cuts
        removedSentenceIDs = removed; shortenedSentenceIDs = shortened
    }
    public func applying(to project: Project) throws -> Sequence {
        guard matches(project) else { throw ProjectError("대본을 확인한 뒤 프로젝트가 변경되었습니다. 문장을 다시 선택하세요.") }
        let sequence = try TimelineCutting.remove(cuts, from: project, operation: .transcript)
        return try TranscriptEditing.applying(wordEdits, to: sequence, in: project)
    }
}

public enum TranscriptEditing {
    public static func sentences(in project: Project) -> [TranscriptSentence] {
        CaptionQuery.entries(in: project.sequence, role: .original).compactMap { entry in
            guard let title = entry.clip.title else { return nil }
            let text = title.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptSentence(id: entry.clip.id, text: text, start: entry.clip.start, end: entry.clip.end, trackID: entry.track.id,
                                      parentClipID: entry.clip.connection?.parentID, speaker: entry.clip.captionMetadata?.speaker,
                                      language: entry.clip.captionMetadata?.language, hidden: !entry.isVisible)
        }
    }

    // MARK: Search and candidates

    /// NFC, lowercased, punctuation/symbols removed, whitespace collapsed. Korean syllables stay intact.
    public static func normalized(_ text: String) -> String {
        let composed = text.precomposedStringWithCanonicalMapping.lowercased()
        let removable = CharacterSet.punctuationCharacters.union(.symbols).union(CharacterSet(charactersIn: "…~"))
        let scalars = composed.unicodeScalars.map { removable.contains($0) ? " " : String($0) }.joined()
        return scalars.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Sentences containing every word of `query` (order-independent, normalization-insensitive).
    public static func matches(_ query: String, in sentences: [TranscriptSentence]) -> [UUID] {
        let words = normalized(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        return sentences.filter { sentence in
            let text = normalized(sentence.text)
            return words.allSatisfy { text.contains($0) }
        }.map(\.id)
    }

    /// Hesitation words that make up a whole caption on their own. Candidates only; the user decides.
    public static let fillerWords: Set<String> = [
        "음", "음음", "으음", "어", "어어", "에", "에에", "아", "흠", "엄", "그", "저", "뭐", "에이",
        "um", "umm", "uh", "uhh", "uhm", "hmm", "hm", "er", "erm", "ah", "eh", "mm", "mhm",
        "えー", "えっと", "えーと", "ええと", "あの", "あのー", "うーん", "あー", "まあ", "えと",
    ]
    private static let elongatable: Set<Character> = ["음", "어", "아", "에", "흠", "엄", "으", "m", "h", "u", "e", "ー"]

    public static func isFiller(_ text: String) -> Bool {
        let tokens = normalized(text).split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy { token in
            if fillerWords.contains(token) { return true }
            // "어어어", "음…", "ummm": one hesitation sound repeated.
            let unique = Set(token)
            return token.count >= 2 && unique.count <= 2 && unique.isSubset(of: elongatable)
        }
    }

    public static func fillerCandidates(in sentences: [TranscriptSentence]) -> [UUID] {
        sentences.filter { isFiller($0.text) }.map(\.id)
    }

    /// Earlier takes of a line said again shortly after (similar text) and false starts (a line that the next
    /// one begins with). Returns the earlier sentence of each pair; the later, complete take is kept.
    public static func retakeCandidates(in sentences: [TranscriptSentence], window: Int = 3, threshold: Double = 0.75,
                                        maximumGap: MediaTime = MediaTime(seconds: 20)) -> [UUID] {
        let ordered = sentences.sorted { $0.start < $1.start }
        let texts = ordered.map { normalized($0.text).replacingOccurrences(of: " ", with: "") }
        var result: [UUID] = []
        for i in ordered.indices {
            let a = texts[i]
            guard a.count >= 3, !isFiller(ordered[i].text) else { continue }
            for j in (i + 1)..<min(ordered.count, i + 1 + window) {
                guard ordered[j].start - ordered[i].end <= maximumGap else { break }
                let b = texts[j]
                guard b.count >= 3 else { continue }
                let falseStart = b.count > a.count && b.hasPrefix(a)
                if falseStart || (min(a.count, b.count) >= 4 && similarity(a, b) >= threshold) { result.append(ordered[i].id); break }
            }
        }
        return result
    }

    /// 1 − edit distance / longer length, on characters.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count), current = Array(repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }

    // MARK: Plan

    public static func makePlan(project: Project, selected: Set<UUID>, mode: TranscriptCutMode,
                                options: TranscriptCutOptions = TranscriptCutOptions()) throws -> TranscriptCutPlan {
        try ProjectValidator.validate(project)
        guard options.maximumPause >= .zero, options.maximumPause <= MediaTime(seconds: 10),
              options.keepPadding >= .zero, options.keepPadding <= MediaTime(seconds: 2) else { throw ProjectError("쉼 길이는 0~10초, 남길 여유는 0~2초여야 합니다.") }
        let all = sentences(in: project).sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        guard selected.isSubset(of: Set(all.map(\.id))) else { throw ProjectError("대본에 없는 문장이 선택되었습니다. 대본을 다시 불러오세요.") }
        guard !selected.isEmpty else { return TranscriptCutPlan(project: project, mode: mode, selected: [], cuts: [], removed: [], shortened: []) }
        let rate = project.sequence.frameRate, duration = project.sequence.duration
        let clips = Dictionary(uniqueKeysWithValues: project.sequence.tracks.flatMap(\.clips).map { ($0.id, $0) })
        let chosen = all.filter { selected.contains($0.id) }, others = all.filter { !selected.contains($0.id) }
        var raw: [TimelineCut] = []
        switch mode {
        case .removeSelected:
            for sentence in chosen {
                if let overlap = others.first(where: { $0.start < sentence.end && $0.end > sentence.start }) {
                    throw ProjectError("선택한 문장 “\(sentence.text.prefix(20))”이(가) 남길 문장 “\(overlap.text.prefix(20))”과(와) 시간이 겹칩니다. 자막 시간을 먼저 조정하세요.")
                }
                // Never reach into a sentence that stays.
                let lower = others.filter { $0.end <= sentence.start }.map(\.end).max() ?? .zero
                let upper = min(others.filter { $0.start >= sentence.end }.map(\.start).min() ?? duration, duration)
                var end = sentence.end
                if options.includeFollowingPause {
                    let next = all.first { $0.start >= sentence.end && $0.id != sentence.id }
                    let pauseEnd = next?.start ?? sentence.parentClipID.flatMap { clips[$0]?.end }
                    if let pauseEnd, pauseEnd > end, pauseEnd - end <= options.maximumPause { end = min(pauseEnd, upper) }
                }
                var start = try TimelineCutting.frameBoundary(sentence.start, rate: rate, up: false)
                if start < lower { start = sentence.start }
                var finish = try TimelineCutting.frameBoundary(min(end, duration), rate: rate, up: true)
                if finish > upper { finish = min(end, upper) }
                if finish > start { raw.append(TimelineCut(start: start, end: finish)) }
            }
        case .keepSelected:
            var kept: [TimelineCut] = []
            for sentence in chosen {
                let previousOther = others.filter { $0.end <= sentence.start }.map(\.end).max() ?? .zero
                let nextOther = others.filter { $0.start >= sentence.end }.map(\.start).min() ?? duration
                let begin = max(previousOther, sentence.start >= options.keepPadding ? sentence.start - options.keepPadding : .zero)
                let finish = min(nextOther, min(duration, sentence.end + options.keepPadding))
                kept.append(TimelineCut(start: begin, end: max(finish, begin)))
            }
            var cursor = MediaTime.zero
            for interval in TimelineCutting.merged(kept) {
                if interval.start > cursor { raw.append(TimelineCut(start: cursor, end: interval.start)) }
                cursor = max(cursor, interval.end)
            }
            if cursor < duration { raw.append(TimelineCut(start: cursor, end: duration)) }
            // Removal edges move inward to frame boundaries so kept speech never loses a frame.
            raw = try raw.compactMap { cut in
                let start = try TimelineCutting.frameBoundary(cut.start, rate: rate, up: true)
                let finish = try TimelineCutting.frameBoundary(cut.end, rate: rate, up: false)
                let begin = cut.start == .zero ? .zero : start, end = cut.end == duration ? duration : finish
                return end > begin ? TimelineCut(start: begin, end: end) : nil
            }
        }
        let cuts = TimelineCutting.merged(raw)
        try TimelineCutting.validate(cuts, sequenceDuration: duration)
        var removed: Set<UUID> = [], shortened: Set<UUID> = []
        for sentence in all {
            let covered = cuts.reduce(MediaTime.zero) { total, cut in
                let overlap = min(cut.end, sentence.end) - max(cut.start, sentence.start)
                return overlap > .zero ? total + overlap : total
            }
            if covered >= sentence.duration { removed.insert(sentence.id) } else if covered > .zero { shortened.insert(sentence.id) }
        }
        return TranscriptCutPlan(project: project, mode: mode, selected: selected, cuts: cuts, removed: removed, shortened: shortened)
    }
}
