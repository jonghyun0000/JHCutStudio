import Foundation

/// One recognised word with ABSOLUTE source times in seconds (the same time base as `CaptionCue`).
/// Only engines that measure word timing (Apple SpeechTranscriber) supply these.
public struct RecognizedWord: Codable, Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
}

/// A word of a caption, in seconds from the caption's start at the time the timing was made.
public struct CaptionWord: Codable, Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
}

/// Measured word timing of a caption clip (2026-11-08). Kept through trims and speed edits the same
/// way as `TitleAnimation`: reference time = timeOffset + local time × timeScale.
public struct CaptionWordTiming: Codable, Equatable, Sendable {
    public var words: [CaptionWord]
    public var timeOffset: Double?
    public var timeScale: Double?
    public init(words: [CaptionWord], timeOffset: Double? = nil, timeScale: Double? = nil) {
        self.words = words; self.timeOffset = timeOffset; self.timeScale = timeScale
    }
    /// Clip-local seconds of a reference time.
    public func localTime(ofReference reference: Double) -> Double {
        let scale = timeScale ?? 1
        return (reference - (timeOffset ?? 0)) / (scale > 0 ? scale : 1)
    }
    /// Words of a cue that starts at `begin` (absolute source seconds) on a clip played at `rate`.
    public static func make(words: [RecognizedWord]?, begin: Double, rate: Double) -> CaptionWordTiming? {
        guard let words, !words.isEmpty, rate > 0, rate.isFinite else { return nil }
        let mapped = words.compactMap { word -> CaptionWord? in
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, word.start.isFinite, word.end.isFinite else { return nil }
            return CaptionWord(text: text, start: (word.start - begin) / rate, end: (max(word.start, word.end) - begin) / rate)
        }
        return mapped.isEmpty ? nil : CaptionWordTiming(words: mapped)
    }
    /// Timing of two adjacent captions joined into one that starts where `first` starts.
    /// `gap` is the second caption's start minus the first's, in seconds.
    public static func joined(_ first: CaptionWordTiming?, _ second: CaptionWordTiming?, gap: Double) -> CaptionWordTiming? {
        guard let first, let second else { return nil }
        let a = first.words.map { CaptionWord(text: $0.text, start: first.localTime(ofReference: $0.start), end: first.localTime(ofReference: $0.end)) }
        let b = second.words.map { CaptionWord(text: $0.text, start: gap + second.localTime(ofReference: $0.start), end: gap + second.localTime(ofReference: $0.end)) }
        return CaptionWordTiming(words: a + b)
    }
}

/// Where each word of a caption is and when it starts, for the word-highlight caption style.
public struct CaptionWordSpan: Equatable, Sendable {
    /// UTF-16 range in the caption text.
    public let location: Int
    public let length: Int
    /// Clip-local seconds.
    public let start: Double
    /// True when the time was measured by the recogniser; false when estimated from word length.
    public let measured: Bool
    public init(location: Int, length: Int, start: Double, measured: Bool) {
        self.location = location; self.length = length; self.start = start; self.measured = measured
    }
}

public enum CaptionWordHighlight {
    /// Word spans of `text` in clip-local seconds. Measured words are used when every one of them is
    /// found, in order, in the current text. Otherwise (the text was edited, or it is a translation)
    /// the words are the space-separated tokens, timed in proportion to their length over the clip.
    public static func spans(text: String, timing: CaptionWordTiming?, duration: Double) -> [CaptionWordSpan] {
        let source = text as NSString
        guard source.length > 0 else { return [] }
        if let timing, !timing.words.isEmpty {
            var cursor = 0, measured: [CaptionWordSpan] = []
            for word in timing.words {
                let found = source.range(of: word.text, options: [], range: NSRange(location: cursor, length: source.length - cursor))
                guard found.location != NSNotFound, found.length > 0 else { measured = []; break }
                measured.append(CaptionWordSpan(location: found.location, length: found.length, start: timing.localTime(ofReference: word.start), measured: true))
                cursor = found.location + found.length
            }
            if !measured.isEmpty { return measured }
        }
        return estimated(source, duration: duration)
    }
    /// The word being spoken at clip-local `time`: the last word that has started. nil before the first.
    public static func activeIndex(_ spans: [CaptionWordSpan], at time: Double) -> Int? {
        guard let first = spans.first, time >= first.start else { return nil }
        return spans.lastIndex { $0.start <= time }
    }
    static func estimated(_ source: NSString, duration: Double) -> [CaptionWordSpan] {
        var tokens: [(NSRange, Int)] = []
        var index = 0
        func isSpace(_ c: unichar) -> Bool { UnicodeScalar(c).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false }
        while index < source.length {
            while index < source.length, isSpace(source.character(at: index)) { index += 1 }
            let begin = index
            while index < source.length, !isSpace(source.character(at: index)) { index += 1 }
            guard index > begin else { continue }
            let range = NSRange(location: begin, length: index - begin)
            let weight = source.substring(with: range).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            tokens.append((range, max(1, weight)))
        }
        guard !tokens.isEmpty else { return [] }
        let total = Double(tokens.reduce(0) { $0 + $1.1 })
        let length = max(0, duration.isFinite ? duration : 0)
        var before = 0
        return tokens.map { range, weight in
            defer { before += weight }
            return CaptionWordSpan(location: range.location, length: range.length, start: length * Double(before) / total, measured: false)
        }
    }
}
