import Foundation
@preconcurrency import AVFoundation
import Speech

/// Readiness of Apple's on-device speech recogniser for one language.
public enum SystemSpeechStatus: String, Equatable, Sendable {
    /// The language model is on this Mac: captions can be made now, offline.
    case ready
    /// macOS supports the language but its model must be downloaded first (user consent, managed by macOS).
    case needsDownload
    case unsupportedLanguage
    /// Older macOS (before 26) or the service is not available on this Mac.
    case unavailable
}

/// Apple's on-device SpeechTranscriber (macOS 26 and later), added 2026-11-08.
///
/// Why: on the four real iPhone clips of the accuracy dataset, Whisper base repeated one line more than
/// ten times, emitted bracket lines (“[네네]” ×9) and drifted into Japanese, while SpeechTranscriber returned
/// coherent Korean sentences in 1–2 s for 30–120 s of audio, with a measured time for every word. There is
/// still no human reference transcript, so this is a qualitative comparison, not an accuracy figure.
/// Audio never leaves the Mac. Whisper stays available (language auto-detection, mixed-language clips,
/// older macOS).
public enum SystemSpeechRecognition {
    public static let engineName = "Apple SpeechTranscriber (macOS 26, on device)"
    /// Languages offered in the editor (the recogniser itself supports more).
    public static let languages = ["ko", "ja", "en"]
    public static func localeIdentifier(for language: String) -> String? {
        switch language { case "ko": return "ko-KR"; case "ja": return "ja-JP"; case "en": return "en-US"; default: return nil }
    }
    /// The recogniser needs a language up front. "auto" becomes the first preferred system language it
    /// offers, else Korean.
    public static func resolvedLanguage(_ requested: String, preferred: [String] = Locale.preferredLanguages) -> String {
        if languages.contains(requested) { return requested }
        for identifier in preferred {
            let code = identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? ""
            if languages.contains(code) { return code }
        }
        return "ko"
    }
    public static func status(language: String) async -> SystemSpeechStatus {
        guard #available(macOS 26.0, *) else { return .unavailable }
        guard let identifier = localeIdentifier(for: language) else { return .unsupportedLanguage }
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        let target = Locale(identifier: identifier).identifier(.bcp47)
        if await SpeechTranscriber.installedLocales.contains(where: { $0.identifier(.bcp47) == target }) { return .ready }
        return await SpeechTranscriber.supportedLocales.contains(where: { $0.identifier(.bcp47) == target }) ? .needsDownload : .unsupportedLanguage
    }
    /// Explicit consent boundary: asks macOS to download and install the speech model of a language.
    /// Call only from a user-approved button; never at startup or from a transcription.
    public static func installLanguage(_ language: String, approvedByUser: Bool, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard approvedByUser else { throw AudioAnalysisError("시스템 음성 모델을 내려받으려면 먼저 동의해야 합니다.") }
        guard #available(macOS 26.0, *) else { throw AudioAnalysisError("Apple 음성 인식은 macOS 26 이상에서 사용할 수 있습니다.") }
        guard let identifier = localeIdentifier(for: language) else { throw AudioAnalysisError("이 언어는 Apple 음성 인식을 지원하지 않습니다.") }
        let module = SpeechTranscriber(locale: Locale(identifier: identifier), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
        let observation = request.progress.observe(\.fractionCompleted, options: [.new]) { value, _ in progress?(value.fractionCompleted) }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
    }

    /// One recognised phrase: the recogniser's text runs with their times relative to the audio start.
    struct Run { var text: String; var start: Double; var end: Double }

    /// Recognises `[sourceStart, sourceStart + duration)` of `url`. Cue and word times are absolute
    /// source seconds, like `LocalTranscription`. Each cue is one recogniser phrase with its words;
    /// `CaptionEditing.sentenceCues` later splits long phrases at word boundaries.
    public static func transcribe(url: URL, sourceStart: MediaTime = .zero, duration: MediaTime, language: String,
                                  channel: Int = -1, audioSelection: AudioChannelSelection? = nil,
                                  progress: (@Sendable (Double?) -> Void)? = nil) async throws -> LocalTranscript {
        guard #available(macOS 26.0, *) else { throw AudioAnalysisError("Apple 음성 인식은 macOS 26 이상에서 사용할 수 있습니다. Whisper 엔진을 고르세요.") }
        guard duration > .zero, sourceStart >= .zero else { throw AudioAnalysisError("인식할 구간이 올바르지 않습니다.") }
        guard let identifier = localeIdentifier(for: language) else { throw AudioAnalysisError("Apple 음성 인식은 한국어·일본어·영어를 지원합니다.") }
        switch await status(language: language) {
        case .ready: break
        case .needsDownload: throw AudioAnalysisError("이 언어의 Apple 음성 모델이 아직 이 Mac에 없습니다. 음성 엔진 설정에서 내려받은 뒤 다시 시도하세요.")
        case .unsupportedLanguage: throw AudioAnalysisError("이 언어는 Apple 음성 인식을 지원하지 않습니다.")
        case .unavailable: throw AudioAnalysisError("Apple 음성 인식을 지금 사용할 수 없습니다. Whisper 엔진을 고르세요.")
        }
        let begun = Date()
        progress?(0)
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("JHCutSystemSpeech-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let wav = workspace.appendingPathComponent("source.wav")
        let selection: AudioChannelSelection
        if let audioSelection { selection = audioSelection }
        else { selection = try await AudioChannelSelection.resolve(url: url, sourceStart: sourceStart, duration: duration, preferredChannel: channel) }
        var channelIndex = 0
        let extracted = try await LocalTranscription.extractAudio(url: url, sourceStart: sourceStart, duration: duration, destination: wav,
                                                                  preferredChannel: channel, audioSelection: selection) { channelIndex = $0 }
        try Task.checkCancellation()
        progress?(0.1)
        let phrases = try await recognize(wav: wav, locale: Locale(identifier: identifier), audioSeconds: extracted, progress: progress)
        try Task.checkCancellation()
        let limit = sourceStart.seconds + extracted
        var cues = cues(from: phrases, sourceStart: sourceStart.seconds, limit: limit)
        cues.sort { $0.start < $1.start }
        progress?(1)
        var transcript = LocalTranscript(cues: cues, engine: engineName, language: language, sourceStart: sourceStart,
                                         duration: min(duration, MediaTime(seconds: extracted)), elapsedSeconds: Date().timeIntervalSince(begun),
                                         sourceChannelIndex: channelIndex, audioSelection: selection)
        transcript.computedWindows = 1
        return transcript
    }

    @available(macOS 26.0, *)
    static func recognize(wav: URL, locale: Locale, audioSeconds: Double, progress: (@Sendable (Double?) -> Void)?) async throws -> [[Run]] {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: wav)
        let collector = Task { () throws -> [[Run]] in
            var phrases: [[Run]] = []
            for try await result in transcriber.results {
                var runs: [Run] = []
                for run in result.text.runs {
                    let text = String(result.text[run.range].characters)
                    if let range = run.audioTimeRange {
                        runs.append(Run(text: text, start: range.start.seconds, end: range.end.seconds))
                    } else if !runs.isEmpty {
                        // Untimed text (punctuation) belongs to the word before it.
                        runs[runs.count - 1].text += text
                    }
                }
                if !runs.isEmpty {
                    phrases.append(runs)
                    if audioSeconds > 0, let end = runs.last?.end { progress?(0.1 + 0.85 * min(1, max(0, end / audioSeconds))) }
                }
            }
            return phrases
        }
        do {
            try await withTaskCancellationHandler {
                if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
                else { await analyzer.cancelAndFinishNow() }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        try Task.checkCancellation()
        return try await collector.value
    }

    /// Phrases → cues (absolute source seconds). Text keeps the recogniser's own spacing; a short tail
    /// keeps the last word on screen without running into the next phrase.
    static func cues(from phrases: [[Run]], sourceStart: Double, limit: Double, tail: Double = 0.25) -> [CaptionCue] {
        let usable = phrases.compactMap { runs -> (text: String, words: [RecognizedWord])? in
            let words = runs.compactMap { run -> RecognizedWord? in
                let text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, run.start.isFinite, run.end.isFinite else { return nil }
                let start = min(limit, max(sourceStart, sourceStart + run.start))
                return RecognizedWord(text: text, start: start, end: min(limit, max(start, sourceStart + run.end)))
            }
            let text = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty, text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
            return (text, words)
        }
        var cues: [CaptionCue] = []
        for (index, phrase) in usable.enumerated() {
            let start = phrase.words[0].start
            let nextStart = index + 1 < usable.count ? usable[index + 1].words[0].start : limit
            var end = min(limit, nextStart, (phrase.words.last?.end ?? start) + tail)
            if end - start < 0.2 { end = min(limit, max(end, start + 0.2)) }
            guard end > start else { continue }
            cues.append(CaptionCue(start: MediaTime(seconds: start), duration: MediaTime(seconds: end - start), text: phrase.text, words: phrase.words))
        }
        return cues
    }
}
