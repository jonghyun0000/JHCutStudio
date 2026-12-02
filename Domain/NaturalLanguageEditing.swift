import Foundation

// MARK: - Natural-language editing (U4, 2026-10-31)
//
// A request such as “앞 3초 잘라줘 그리고 배경음악 볼륨 30%로” becomes typed steps. Times and amounts are read by
// deterministic parsers (an on-device language model may help choose the operation, but never supplies numbers that
// are not literally in the request). Every plan is shown before it is applied, and document edits are one Undo step.

public enum NLTarget: String, Codable, CaseIterable, Sendable {
    case selected, music, dialogue, all
}

public enum NLIntent: Equatable, Sendable {
    case trimStart(seconds: Double)
    case trimEnd(seconds: Double)
    /// end nil = to the end of the timeline.
    case cutRange(start: Double, end: Double?)
    case keepRange(start: Double, end: Double)
    case keepStart(seconds: Double)
    case keepEnd(seconds: Double)
    case split(at: Double?)
    case marker(at: Double?, name: String?)
    case volume(target: NLTarget, factor: Double, absolute: Bool)
    case mute(target: NLTarget)
    case speed(factor: Double)
    case title(text: String, at: Double?, duration: Double)
    case fadeIn(seconds: Double)
    case fadeOut(seconds: Double)
    case removeFillers
    case removeSilence
    case findScenes
    case findShorts
    case seek(to: Double)
    case seekToEnd
    case undo
    case redo
}

public struct NLParseFailure: Error, Equatable, Sendable {
    public enum Reason: String, Sendable { case empty, unknown, missingTime, missingAmount, missingText, ambiguous }
    public let clause: String
    public let reason: Reason
}

public enum NLTimeParser {
    private static let sino: [Character: Int] = ["일": 1, "이": 2, "삼": 3, "사": 4, "오": 5, "육": 6, "칠": 7, "팔": 8, "구": 9]
    private static let native: [String: Int] = ["한": 1, "두": 2, "세": 3, "네": 4, "다섯": 5, "여섯": 6, "일곱": 7, "여덟": 8, "아홉": 9, "열": 10, "스무": 20, "서른": 30, "마흔": 40, "쉰": 50]

    /// 1…99 written in Sino-Korean (“삼십오”) or a small native word (“세”, “열”).
    static func koreanNumber(_ word: String) -> Int? {
        if let n = native[word] { return n }
        guard !word.isEmpty, word.allSatisfy({ sino[$0] != nil || $0 == "십" }) else { return nil }
        if word == "십" { return 10 }
        var total = 0, current = 0
        for character in word {
            if character == "십" { total += max(1, current) * 10; current = 0 } else { current = sino[character]! }
        }
        return total + current
    }

    struct Match { let range: Range<String.Index>; let seconds: Double }

    /// All time expressions in `text`, in order: “1:20”, “01:02:03.5”, “1분 20초”, “1분 반”, “90초”, “3 seconds”, “2m10s”, “삼십 초”.
    static func expressions(in text: String) -> [Match] {
        var result: [Match] = []
        let clock = try! NSRegularExpression(pattern: #"(?<![\d.])(\d{1,2}):(\d{1,2})(?::(\d{1,2}))?(?:\.(\d+))?(?![\d:])"#)
        let ns = text as NSString
        for m in clock.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let a = Double(ns.substring(with: m.range(at: 1)))!, b = Double(ns.substring(with: m.range(at: 2)))!
            var seconds: Double
            if m.range(at: 3).location != NSNotFound { seconds = a * 3600 + b * 60 + Double(ns.substring(with: m.range(at: 3)))! } else { seconds = a * 60 + b }
            if m.range(at: 4).location != NSNotFound { seconds += Double("0." + ns.substring(with: m.range(at: 4)))! }
            result.append(Match(range: Range(m.range, in: text)!, seconds: seconds))
        }
        // Unit sequences: number + unit, repeated (1분 20초 / 1 min 20 s / 2m10s / 1분 반).
        let number = #"(\d+(?:\.\d+)?|[일이삼사오육칠팔구십]{1,3}|한|두|세|네|다섯|여섯|일곱|여덟|아홉|열|스무|서른|마흔|쉰)"#
        // Korean units take particles (“3초에”, “1분까지”); Latin units must end the word.
        let unit = #"(시간|분|초|(?:hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z]))"#
        let piece = try! NSRegularExpression(pattern: number + #"\s*"# + unit + #"(\s*반)?"#)
        let matches = piece.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var group: [(NSRange, Double)] = []
        func flush() {
            guard let first = group.first, let last = group.last else { return }
            let range = NSRange(location: first.0.location, length: last.0.location + last.0.length - first.0.location)
            if let swift = Range(range, in: text), !result.contains(where: { $0.range.overlaps(swift) }) {
                result.append(Match(range: swift, seconds: group.reduce(0) { $0 + $1.1 }))
            }
            group = []
        }
        for m in matches {
            let raw = ns.substring(with: m.range(at: 1)), unitText = ns.substring(with: m.range(at: 2)).lowercased()
            guard let value = Double(raw) ?? koreanNumber(raw).map(Double.init) else { continue }
            // “이분”, “두 분” (this/two people) are not times: spelled-out numbers count before 분 only when they are
            // unmistakable (contain 십 or have two or more syllables); native numbers only before 초/시간.
            if Double(raw) == nil {
                let isNative = native[raw] != nil, isLongSino = raw.count >= 2 || raw.contains("십")
                if unitText == "분" && (isNative || !isLongSino) { continue }
                if unitText == "시간" && !isNative && !isLongSino { continue }
            }
            let scale: Double = unitText.hasPrefix("시간") || unitText.hasPrefix("h") ? 3600 : (unitText == "분" || unitText.hasPrefix("min") || unitText == "m") ? 60 : 1
            let half = m.range(at: 3).location != NSNotFound ? 0.5 * scale : 0
            if let previous = group.last {
                let gap = ns.substring(with: NSRange(location: previous.0.location + previous.0.length, length: m.range.location - previous.0.location - previous.0.length))
                if !gap.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
            }
            group.append((m.range, value * scale + half))
        }
        flush()
        return result.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    public static func seconds(in text: String) -> [Double] { expressions(in: text).map(\.seconds) }
}

public enum NLAmountParser {
    /// Volume or speed factor written as “30%”, “30 퍼센트”, “2배”, “0.5x”, “절반”, “반”, “두 배”, “-6dB”.
    public static func factor(in text: String) -> (value: Double, percent: Bool)? {
        let ns = text as NSString
        func first(_ pattern: String) -> NSTextCheckingResult? {
            (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))
        }
        if let m = first(#"(-?\d+(?:\.\d+)?)\s*(?:%|퍼센트|percent)"#) { return (Double(ns.substring(with: m.range(at: 1)))! / 100, true) }
        if let m = first(#"(-?\d+(?:\.\d+)?)\s*(?:dB|db|데시벨)"#) { return (pow(10, Double(ns.substring(with: m.range(at: 1)))! / 20), false) }
        if let m = first(#"(\d+(?:\.\d+)?)\s*(?:배|x(?![a-z])|×)"#) { return (Double(ns.substring(with: m.range(at: 1)))!, false) }
        if let m = first(#"(한|두|세|네)\s*배"#), let n = NLTimeParser.koreanNumber(ns.substring(with: m.range(at: 1))) { return (Double(n), false) }
        if text.contains("절반") || text.contains("반으로") || text.contains("half") || text.contains("halve") { return (0.5, false) }
        if text.contains("double") || text.contains("twice") { return (2, false) }
        return nil
    }
}

public enum NLCommandParser {
    static let cutWords = ["잘라", "자르", "삭제", "지워", "지우", "없애", "빼줘", "빼 줘", "날려", "제거", "cut", "trim", "remove", "delete", "drop"]
    static let splitWords = ["나눠", "나누", "분할", "끊어", "끊", "split"]
    static let keepWords = ["남겨", "남기", "keep"]
    static let markerWords = ["마커", "marker", "표시해"]
    static let volumeWords = ["볼륨", "음량", "소리", "volume", "loud", "quiet", "louder", "quieter"]
    static let lowerWords = ["줄여", "줄이", "낮춰", "낮추", "작게", "lower", "quieter", "reduce", "decrease", "down"]
    static let raiseWords = ["키워", "키우", "높여", "높이", "크게", "louder", "raise", "increase", "boost", "up"]
    static let muteWords = ["음소거", "뮤트", "소리 꺼", "소리를 꺼", "소리 없애", "꺼줘", "꺼 줘", "꺼 주세요", "mute", "turn off"]
    static let speedWords = ["배속", "속도", "빠르게", "느리게", "speed", "faster", "slower", "slow motion"]
    static let titleWords = ["자막", "제목", "텍스트", "글자", "타이틀", "title", "caption", "text"]
    static let addWords = ["넣어", "넣", "추가", "달아", "붙여", "add", "insert", "put"]
    static let fillerWords = ["군말", "필러", "추임새", "음 어", "filler", "um", "uh"]
    static let silenceWords = ["무음", "침묵", "조용한 부분", "silence", "silent"]
    static let sceneWords = ["장면", "씬", "scene"]
    static let shortsWords = ["쇼츠", "숏폼", "하이라이트", "short", "highlight"]
    static let seekWords = ["이동", "가줘", "가 줘", "go to", "jump to", "seek"]
    static let fadeOutWords = ["페이드아웃", "페이드 아웃", "fade out", "fade-out", "서서히 사라", "서서히 어둡"]
    static let fadeInWords = ["페이드인", "페이드 인", "fade in", "fade-in", "서서히 나타", "서서히 밝아"]
    static let undoWords = ["실행취소", "실행 취소", "되돌려", "undo"]
    static let redoWords = ["다시 실행", "재실행", "redo"]
    static let startWords = ["앞", "처음", "시작", "첫", "intro", "beginning", "start", "first", "opening"]
    static let endWords = ["끝", "마지막", "뒤", "ending", "end", "last", "outro"]
    static let musicWords = ["배경음악", "배경 음악", "음악", "bgm", "브금", "music", "background"]
    static let dialogueWords = ["대사", "목소리", "음성", "말소리", "voice", "dialogue", "speech"]
    static let allWords = ["전체", "모든", "모두", "everything", "all"]
    static let selectedWords = ["선택", "이 클립", "selected", "this clip"]

    static func has(_ text: String, _ words: [String]) -> Bool {
        words.contains { word in
            guard word.allSatisfy({ $0.isASCII }) else { return text.contains(word) }
            // English words must stand alone (“cut” is not in “cute”).
            return text.range(of: #"(?<![a-z])"# + NSRegularExpression.escapedPattern(for: word) + #"(?:s|es)?(?![a-z])"#, options: .regularExpression) != nil
        }
    }

    /// Lowercased, NFC, unified quotes and digits, single spaces.
    public static func normalized(_ text: String) -> String { preservingCase(text).lowercased() }

    /// NFC, unified quotes and digits, single spaces; letter case is kept (titles keep the user's spelling).
    public static func preservingCase(_ text: String) -> String {
        var value = text.precomposedStringWithCanonicalMapping
        let map: [Character: Character] = ["“": "\"", "”": "\"", "‘": "'", "’": "'", "「": "\"", "」": "\"", "『": "\"", "』": "\"", "：": ":", "～": "~", "％": "%"]
        value = String(value.map { map[$0] ?? $0 })
        value = value.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? value
        return value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Splits “A 하고 B”, “A, 그리고 B”, “A then B”, and Korean “-고 ” after a verb stem.
    public static func clauses(_ text: String) -> [String] {
        var value = preservingCase(text)
        // Protect quoted text from splitting.
        var quotes: [String] = []
        if let regex = try? NSRegularExpression(pattern: #""[^"]*"|'[^']*'"#) {
            let ns = value as NSString
            let found = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
            quotes = found.map { ns.substring(with: $0.range) }
            for (index, m) in found.enumerated().reversed() { value = (value as NSString).replacingCharacters(in: m.range, with: "§\(index)§") }
        }
        let separators = [#"\s*(?:,|，|;|\.(?!\d))\s*"#, #"\s+(?:그리고|그다음|그 다음|그다음에|그 다음에|다음에|그런 다음|and then|then|also|and)\s+"#,
                          #"(?<=(?:자르|지우|삭제하|없애|줄이|키우|낮추|높이|넣|추가하|나누|분할하|맞추|빼|남기|이동하|날리|만들|찾))고\s+"#, #"(?<=하)고\s+"#, #"\s*(?:한|하고) (?:뒤|후)에?\s+"#]
        var parts = [value]
        for pattern in separators {
            parts = parts.flatMap { part in
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return [part] }
                let ns = part as NSString
                var pieces: [String] = [], cursor = 0
                for m in regex.matches(in: part, range: NSRange(location: 0, length: ns.length)) {
                    pieces.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))); cursor = m.range.location + m.range.length
                }
                pieces.append(ns.substring(from: cursor))
                return pieces
            }
        }
        return parts.map { part in
            var restored = part
            for (index, quote) in quotes.enumerated().reversed() { restored = restored.replacingOccurrences(of: "§\(index)§", with: quote) }
            return restored.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    public static func parse(_ text: String) -> Result<[NLIntent], NLParseFailure> {
        let parts = clauses(text)
        guard !parts.isEmpty else { return .failure(NLParseFailure(clause: text, reason: .empty)) }
        var intents: [NLIntent] = []
        for clause in parts {
            switch parseClause(clause) {
            case .success(let intent): intents.append(intent)
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(intents)
    }

    static func quoted(_ clause: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""([^"]+)"|'([^']+)'"#) else { return nil }
        let ns = clause as NSString
        guard let m = regex.firstMatch(in: clause, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
        return ns.substring(with: r).trimmingCharacters(in: .whitespaces)
    }

    static func target(_ clause: String) -> NLTarget? {
        if has(clause, musicWords) { return .music }
        if has(clause, dialogueWords) { return .dialogue }
        if has(clause, selectedWords) { return .selected }
        if has(clause, allWords) { return .all }
        return nil
    }

    public static func parseClause(_ raw: String) -> Result<NLIntent, NLParseFailure> {
        let clause = normalized(raw)
        func fail(_ reason: NLParseFailure.Reason) -> Result<NLIntent, NLParseFailure> { .failure(NLParseFailure(clause: raw, reason: reason)) }
        // Quoted text is read from the original spelling and kept out of the time parser
        // (a title like "1분 요약" must not become a time).
        let text = quoted(preservingCase(raw))
        let unquoted = clause.replacingOccurrences(of: #""[^"]*"|'[^']*'"#, with: " ", options: .regularExpression)
        if text == nil || !has(unquoted, titleWords + addWords) {
            if has(unquoted, redoWords) { return .success(.redo) }
            if has(unquoted, undoWords) { return .success(.undo) }
        }
        let times = NLTimeParser.seconds(in: unquoted)
        if let text, has(unquoted, titleWords) || has(unquoted, addWords) {
            let duration = durationPhrase(unquoted)
            let place = duration.map { _ in removingDurationPhrase(unquoted) } ?? unquoted
            return .success(.title(text: text, at: NLTimeParser.seconds(in: place).first, duration: duration ?? 3))
        }
        if has(clause, markerWords) { return .success(.marker(at: times.first, name: nil)) }
        if has(clause, fadeOutWords) { return .success(.fadeOut(seconds: times.first ?? 1)) }
        if has(clause, fadeInWords) { return .success(.fadeIn(seconds: times.first ?? 1)) }
        if has(clause, fillerWords) && (has(clause, cutWords) || has(clause, ["정리", "clean"])) { return .success(.removeFillers) }
        if has(clause, silenceWords) { return .success(.removeSilence) }
        if has(clause, shortsWords) { return .success(.findShorts) }
        if has(clause, sceneWords) && !has(clause, cutWords) && !has(clause, speedWords) { return .success(.findScenes) }
        if has(clause, muteWords) { return .success(.mute(target: target(clause) ?? .selected)) }
        if has(clause, speedWords) && !has(clause, volumeWords) {
            guard let amount = NLAmountParser.factor(in: unquoted), amount.value > 0 else {
                if has(clause, ["느리게", "slower", "slow motion"]) { return .success(.speed(factor: 0.5)) }
                if has(clause, ["빠르게", "faster"]) { return .success(.speed(factor: 1.5)) }
                return fail(.missingAmount)
            }
            return .success(.speed(factor: amount.percent ? amount.value : amount.value))
        }
        if has(clause, volumeWords) || target(clause) == .music && (has(clause, lowerWords) || has(clause, raiseWords)) {
            let chosen = target(clause) ?? .selected
            let lower = has(clause, lowerWords), raise = has(clause, raiseWords)
            if let amount = NLAmountParser.factor(in: unquoted) {
                // “30%로” / “to 30%” sets the level; “30% 줄여” / “by 30%” changes it by that much.
                let absolute = amount.percent && (clause.contains("%로") || clause.contains("% 로") || clause.contains("퍼센트로") || clause.contains("to ") || !(lower || raise))
                if amount.percent, !absolute { return .success(.volume(target: chosen, factor: lower ? max(0, 1 - amount.value) : 1 + amount.value, absolute: false)) }
                return .success(.volume(target: chosen, factor: amount.value, absolute: absolute))
            }
            if lower { return .success(.volume(target: chosen, factor: 0.7, absolute: false)) }
            if raise { return .success(.volume(target: chosen, factor: 1.4, absolute: false)) }
            return fail(.missingAmount)
        }
        if has(clause, splitWords) || (has(clause, cutWords) && (clause.contains("에서 잘") || clause.contains("에서 자")) && times.count == 1) {
            return .success(.split(at: times.first))
        }
        if has(clause, keepWords) {
            if times.count >= 2 { return .success(.keepRange(start: min(times[0], times[1]), end: max(times[0], times[1]))) }
            if times.count == 1, has(clause, endWords) { return .success(.keepEnd(seconds: times[0])) }
            if times.count == 1, has(clause, startWords) { return .success(.keepStart(seconds: times[0])) }
            return fail(.missingTime)
        }
        if has(clause, cutWords) {
            if times.count >= 2 { return .success(.cutRange(start: min(times[0], times[1]), end: max(times[0], times[1]))) }
            if times.count == 1 {
                let fromHere = clause.contains("부터") || has(clause, ["from"])
                if fromHere && (has(clause, endWords) || clause.contains("끝까지")) { return .success(.cutRange(start: times[0], end: nil)) }
                if clause.contains("까지") || has(clause, ["until", "up to"]) { return .success(.cutRange(start: 0, end: times[0])) }
                if has(clause, endWords) { return .success(.trimEnd(seconds: times[0])) }
                if has(clause, startWords) { return .success(.trimStart(seconds: times[0])) }
                return fail(.ambiguous)
            }
            return fail(.missingTime)
        }
        if has(clause, seekWords) || clause.hasSuffix("로 가") || clause.hasSuffix("으로 가") {
            guard let time = times.first else {
                if has(clause, startWords) { return .success(.seek(to: 0)) }
                if has(clause, endWords) { return .success(.seekToEnd) }
                return fail(.missingTime)
            }
            return .success(.seek(to: time))
        }
        return fail(.unknown)
    }

    static func removingDurationPhrase(_ clause: String) -> String {
        var value = clause
        for pattern in [#"(\d+(?:\.\d+)?)\s*초\s*(?:동안|간)"#, #"for\s+(\d+(?:\.\d+)?)\s*(?:seconds?|secs?|s)\b"#] {
            value = value.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return value
    }

    /// “2초 동안”, “for 2 seconds”, “2초간”.
    static func durationPhrase(_ clause: String) -> Double? {
        let ns = clause as NSString
        for pattern in [#"(\d+(?:\.\d+)?)\s*초\s*(?:동안|간)"#, #"for\s+(\d+(?:\.\d+)?)\s*(?:seconds?|secs?|s)\b"#] {
            if let regex = try? NSRegularExpression(pattern: pattern), let m = regex.firstMatch(in: clause, range: NSRange(location: 0, length: ns.length)) {
                return Double(ns.substring(with: m.range(at: 1)))
            }
        }
        return nil
    }
}
