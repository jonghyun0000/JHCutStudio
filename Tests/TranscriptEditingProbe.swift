import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U1 text-based editing: exact cut planning from captions, sync of every track, translations, markers,
/// refusals, Undo/save, editor flow, and decoded output proving which source moments remain.
@main struct TranscriptEditingProbe {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/TranscriptEditingProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rows: [[String: Any]] = []
        func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
        func rejected(_ work: () throws -> Void) -> String? { do { try work(); return nil } catch { return error.localizedDescription } }
        defer { try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json")) }
        func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

        // ---- Fixture: 20 s talking clip with seven auto captions, three translations, a music bed and markers ----
        let movie = root.appendingPathComponent("talk.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: 20)
        var asset = try await MediaImporter.inspect(url: movie); asset.contentHash = try await FileIdentity.sha256(movie)
        let sourceHash = asset.contentHash
        let bedURL = root.appendingPathComponent("bed.wav")
        do {   // a silent bed: it must be cut like the dialogue but must not disturb the pitch measurements
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: bedURL, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000 * 30)!; buffer.frameLength = 48_000 * 30
            try file.write(from: buffer)
        }
        let music = try await MediaImporter.inspect(url: bedURL)
        func project() throws -> Project {
            var p = Project(name: "대본 편집"); p.sequence.width = 640; p.sequence.height = 360; p.assets = [asset, music]
            let clip = Clip(name: "강의", assetID: asset.id, start: .zero, duration: t(20))
            p.sequence.tracks[0].clips = [clip]
            let cues = [(1.0, 2.4, "안녕하세요 여러분"), (2.6, 3.0, "음…"), (3.2, 5.0, "오늘은 제가"), (5.3, 8.0, "오늘은 제가 소개할 제품은 이것입니다"),
                        (8.2, 10.0, "가격은 만 원입니다"), (12.5, 13.6, "어어"), (14.2, 17.5, "감사합니다 구독 부탁드려요")]
                .map { CaptionCue(start: t($0.0), duration: t($0.1 - $0.0), text: $0.2) }
            let style = Title(text: "", fontSize: 40, colorHex: "FFFFFF")
            var captions = CaptionEditing.automaticClips(cues: cues, source: clip, style: style)
            for i in captions.indices { captions[i].captionMetadata = CaptionMetadata(language: "ko", originalLanguage: "ko", originalText: captions[i].title!.text, generatedText: captions[i].title!.text) }
            p.sequence.tracks[2].clips = captions
            var translations: [Clip] = []
            for (index, english) in [(0, "Hello everyone"), (3, "Today I will introduce this product"), (4, "It costs ten thousand won")] {
                var translated = try CaptionTranslationEditing.translated(captions[index], text: english, sourceLanguage: "ko", targetLanguage: "en", bilingual: false)
                translated.captionMetadata?.translationRevision = CaptionTranslationTracking.revision(for: captions[index], language: "ko", recipe: String(repeating: "b", count: 64))
                translations.append(translated)
            }
            p.sequence.tracks.append(Track(name: "번역", kind: .title, clips: translations))
            p.sequence.tracks[3].clips = [Clip(name: "bed", assetID: music.id, duration: t(20))]
            p.sequence.markers = [TimelineMarker(time: t(9), name: "가격"), TimelineMarker(time: t(11), name: "쉼"), TimelineMarker(time: t(15), name: "인사")]
            try ProjectValidator.validate(p)
            return p
        }
        let base = try project()
        let sentences = TranscriptEditing.sentences(in: base)
        check("Transcript lists the seven original captions in time order, translations excluded", sentences.map(\.text) == ["안녕하세요 여러분", "음…", "오늘은 제가", "오늘은 제가 소개할 제품은 이것입니다", "가격은 만 원입니다", "어어", "감사합니다 구독 부탁드려요"], sentences.map(\.text).joined(separator: " | "))
        check("Every sentence knows its source clip", sentences.allSatisfy { $0.parentClipID == base.sequence.tracks[0].clips[0].id })
        let id = Dictionary(uniqueKeysWithValues: sentences.map { ($0.text, $0.id) })

        // ---- Search and candidates ----
        check("Search finds a word inside a sentence", TranscriptEditing.matches("제품", in: sentences) == [id["오늘은 제가 소개할 제품은 이것입니다"]!])
        let decomposed = "제품".decomposedStringWithCanonicalMapping
        check("Search is insensitive to decomposed Hangul (NFD) input", TranscriptEditing.matches(decomposed, in: sentences).count == 1)
        check("Search needs every word, in any order", TranscriptEditing.matches("이것입니다 오늘은", in: sentences) == [id["오늘은 제가 소개할 제품은 이것입니다"]!] && TranscriptEditing.matches("제품 가격", in: sentences).isEmpty)
        check("Blank search selects nothing", TranscriptEditing.matches("  ", in: sentences).isEmpty)
        check("Filler candidates are the hesitation-only captions", Set(TranscriptEditing.fillerCandidates(in: sentences)) == [id["음…"]!, id["어어"]!])
        check("Filler test keeps real one-word answers", !TranscriptEditing.isFiller("네") && !TranscriptEditing.isFiller("좋아요") && TranscriptEditing.isFiller("Um, uh") && TranscriptEditing.isFiller("えっと") && TranscriptEditing.isFiller("음음음"))
        check("Retake candidate is the abandoned first start", TranscriptEditing.retakeCandidates(in: sentences) == [id["오늘은 제가"]!])
        check("Similarity measures near-duplicate takes", TranscriptEditing.similarity("가격은만원입니다", "가격은만원이에요") >= 0.6 && TranscriptEditing.similarity("abc", "xyz") == 0)

        // ---- Delete selected sentences (fillers) ----
        let fillers: Set<UUID> = [id["음…"]!, id["어어"]!]
        let plan = try TranscriptEditing.makePlan(project: base, selected: fillers, mode: .removeSelected)
        check("Deleting two fillers plans two frame-aligned cuts including the following pauses", plan.cuts == [TimelineCut(start: t(2.6), end: t(3.2)), TimelineCut(start: t(12.5), end: t(14.2))], plan.cuts.map { "\($0.start.seconds)–\($0.end.seconds)" }.joined(separator: ", "))
        check("Plan reports removed sentences and lengths", plan.removedSentenceIDs == fillers && plan.removedDuration == t(2.3) && plan.resultingDuration == t(17.7))
        let noPause = try TranscriptEditing.makePlan(project: base, selected: fillers, mode: .removeSelected, options: TranscriptCutOptions(includeFollowingPause: false))
        let fillerEnd = try TimelineCutting.frameBoundary(t(13.6), rate: base.sequence.frameRate, up: true)
        check("Without pauses only the sentence time is cut", noPause.cuts == [TimelineCut(start: t(2.6), end: t(3.0)), TimelineCut(start: t(12.5), end: fillerEnd)])
        let after = try plan.applying(to: base)
        let originals = CaptionQuery.entries(in: after, role: .original).map(\.clip)
        check("Deleted captions are gone, the rest keep their text", originals.map { $0.title!.text } == ["안녕하세요 여러분", "오늘은 제가", "오늘은 제가 소개할 제품은 이것입니다", "가격은 만 원입니다", "감사합니다 구독 부탁드려요"])
        check("Later captions move earlier by exactly the removed time", originals.map(\.start) == [t(1), t(2.6), t(4.7), t(7.6), t(11.9)], originals.map { String($0.start.seconds) }.joined(separator: ","))
        let translationsAfter = CaptionQuery.entries(in: after, role: .translation).map(\.clip)
        check("Translations follow their originals", translationsAfter.map(\.start) == [t(1), t(4.7), t(7.6)] && translationsAfter.allSatisfy { tr in originals.contains { $0.id == tr.captionMetadata?.translatedFrom } })
        let video = after.tracks[0].clips
        check("The talking clip becomes three source fragments", video.map(\.sourceStart) == [.zero, t(3.2), t(14.2)] && video.map(\.duration) == [t(2.6), t(9.3), t(5.8)])
        check("Music is cut at the same places", after.tracks[3].clips.map(\.duration) == [t(2.6), t(9.3), t(5.8)] && after.tracks[3].clips.map(\.sourceStart) == [.zero, t(3.2), t(14.2)])
        check("Markers ripple with the cuts", after.markers?.map(\.time) == [t(8.4), t(10.4), t(12.7)])
        check("Sequence is 17.7 s", after.duration == t(17.7))
        var history = EditorHistory(project: base)
        try history.apply(.replaceSequence(after))
        check("Whole edit is one Undo step", history.memoryUsage.undoCount == 1)
        history.undo(); check("Undo restores the exact document", history.project == base)
        history.redo(); check("Redo restores the exact edit", history.project.sequence == after)

        // ---- Keep only selected ----
        let keep: Set<UUID> = [id["안녕하세요 여러분"]!, id["오늘은 제가 소개할 제품은 이것입니다"]!, id["감사합니다 구독 부탁드려요"]!]
        let keepPlan = try TranscriptEditing.makePlan(project: base, selected: keep, mode: .keepSelected)
        check("Keep mode removes everything around the kept sentences, never touching neighbours", keepPlan.cuts == [TimelineCut(start: .zero, end: t(0.9)), TimelineCut(start: t(2.5), end: t(5.2)), TimelineCut(start: t(8.1), end: t(14.1)), TimelineCut(start: t(17.6), end: t(20))],
              keepPlan.cuts.map { "\($0.start.seconds)–\($0.end.seconds)" }.joined(separator: ", "))
        let kept = try keepPlan.applying(to: base)
        check("Keep mode leaves 8 s with only the three sentences", kept.duration == t(8) && CaptionQuery.entries(in: kept, role: .original).map { $0.clip.title!.text } == ["안녕하세요 여러분", "오늘은 제가 소개할 제품은 이것입니다", "감사합니다 구독 부탁드려요"])
        check("Kept sentences are complete", keepPlan.removedSentenceIDs.isDisjoint(with: keep) && keepPlan.shortenedSentenceIDs.isEmpty)

        // ---- Refusals and staleness ----
        check("Unknown sentence is refused", rejected { _ = try TranscriptEditing.makePlan(project: base, selected: [UUID()], mode: .removeSelected) } != nil)
        var changed = base; changed.name = "다른 이름"
        check("A plan made for another document state is refused", rejected { _ = try plan.applying(to: changed) } != nil)
        var overlapping = base   // "어어" moved so it overlaps the kept "가격" sentence (8.2–10.0 s)
        overlapping.sequence.tracks[2].clips[5].start = t(9.5)
        overlapping.sequence.tracks[2].clips[5].connection?.sourceStart = t(9.5)
        let overlapMessage = rejected { _ = try TranscriptEditing.makePlan(project: overlapping, selected: [overlapping.sequence.tracks[2].clips[5].id], mode: .removeSelected) }
        check("Deleting a sentence that overlaps a kept one is refused with both texts", overlapMessage?.contains("겹칩니다") == true, overlapMessage ?? "")
        var locked = base; locked.sequence.tracks[3].isLocked = true
        let lockedPlan = try TranscriptEditing.makePlan(project: locked, selected: fillers, mode: .removeSelected)
        let lockedMessage = rejected { _ = try lockedPlan.applying(to: locked) }
        check("A locked track that would be cut refuses the whole edit", lockedMessage?.contains("문장 삭제") == true, lockedMessage ?? "")
        var transitionHistory = EditorHistory(project: base)
        try transitionHistory.apply(.split(trackID: base.sequence.tracks[0].id, clipID: base.sequence.tracks[0].clips[0].id, at: t(11)))
        let splitFirst = transitionHistory.project.sequence.tracks[0].clips.sorted { $0.start < $1.start }[0]
        try transitionHistory.apply(.addTransition(trackID: base.sequence.tracks[0].id, clipID: splitFirst.id, kind: .dissolve, direction: .fromRight, duration: t(0.5)))
        let tp = transitionHistory.project
        let transitionMessage: String?
        if let fillerID = TranscriptEditing.sentences(in: tp).first(where: { $0.text == "음…" })?.id {
            transitionMessage = rejected { _ = try TranscriptEditing.makePlan(project: tp, selected: [fillerID], mode: .removeSelected).applying(to: tp) }
        } else { transitionMessage = "fixture: captions not found after transition" }
        check("A later transition is refused with transcript wording", transitionMessage?.contains("문장을 삭제하세요") == true, transitionMessage ?? "")
        let everything = Set(sentences.map(\.id))
        check("Deleting every sentence still leaves the longer non-speech parts", (try? TranscriptEditing.makePlan(project: base, selected: everything, mode: .removeSelected))?.resultingDuration ?? .zero > .zero)
        check("Silence removal still uses its own wording through the shared engine", TimelineCutting.Operation.silence.transitionRefusal.contains("무음을 제거하세요"))

        // Word edits use measured reference times. This caption is linked to the talking
        // clip and already has an English translation; other captions have no word timings.
        var timed = base
        let spoken = ["오늘은", "제가", "소개할", "제품은", "이것입니다"]
        timed.sequence.tracks[2].clips[3].wordTiming = CaptionWordTiming(words:
            zip(spoken, [(0.0, 0.4), (0.5, 0.9), (1.0, 1.5), (1.6, 2.0), (2.1, 2.7)]).map {
                CaptionWord(text: $0.0, start: $0.1.0, end: $0.1.1)
            })
        let originalID = timed.sequence.tracks[2].clips[3].id
        let tokens = TranscriptEditing.words(in: timed, sentenceID: originalID)
        check("Only independently timed original words can be selected", tokens.map(\.text) == spoken
              && TranscriptEditing.words(in: timed).count == 5 && tokens[2].start == t(6.3) && tokens[2].end == t(6.8))
        var staleText = timed
        staleText.sequence.tracks[2].clips[3].title?.text = "오늘은 제가 다른 소개할 제품은 이것입니다"
        check("An inserted unmeasured word disables cutting, even if every old token still matches",
              TranscriptEditing.words(in: staleText, sentenceID: originalID).isEmpty)
        let phrase: Set<TranscriptWordID> = [tokens[1].id, tokens[2].id]
        let wordPlan = try TranscriptEditing.makeWordPlan(project: timed, selected: phrase, mode: .removeSelected)
        check("Adjacent selected words include their gap", wordPlan.cuts == [TimelineCut(start: t(5.8), end: t(6.8))])
        let wordSequence = try wordPlan.applying(to: timed)
        let revised = CaptionQuery.entries(in: wordSequence, role: .original).map(\.clip).filter { $0.id == originalID || $0.lineageID == originalID }
        let revisedIDs = Set(revised.map(\.id))
        let translations = CaptionQuery.entries(in: wordSequence, role: .translation).map(\.clip).filter { $0.captionMetadata?.translatedFrom.map(revisedIDs.contains) == true }
        check("Surviving caption fragments contain only retained text and measured local highlights",
              revised.map { $0.title?.text } == ["오늘은", "제품은 이것입니다"]
              && revised.map { $0.wordTiming?.words.map(\.text) } == [["오늘은"], ["제품은", "이것입니다"]]
              && abs((revised.last?.wordTiming?.words.first?.start ?? -1) - 0.1) < 0.00001)
        check("Both translated fragments retain their wording for review and cannot burn in stale text", translations.count == 2 && translations.allSatisfy { tr in
            let source = revised.first { $0.id == tr.captionMetadata?.translatedFrom }
            return tr.title?.text == "Today I will introduce this product" && tr.captionHidden == true && tr.wordTiming == nil
                && tr.start == source?.start && tr.duration == source?.duration
                && CaptionTranslationTracking.state(of: tr, source: source, language: "ko", recipe: nil) == .sourceChanged
        })
        var wordHistory = EditorHistory(project: timed)
        try wordHistory.apply(.replaceSequence(wordSequence))
        check("Word-cut history preserves already reconciled caption pieces and is exactly one step",
              wordHistory.project.sequence == wordSequence && wordHistory.memoryUsage.undoCount == 1)
        wordHistory.undo(); check("One Undo restores original measured words, translations and all tracks", wordHistory.project == timed)
        wordHistory.redo(); check("One Redo restores word edit including IDs", wordHistory.project.sequence == wordSequence)
        let wordDoc = root.appendingPathComponent("WordCut.jhcut")
        try ProjectStore.save(wordHistory.project, to: wordDoc)
        check("Reopened word cut keeps text, timing and review state", try ProjectStore.load(from: wordDoc).sequence == wordSequence)
        let phraseOnly = try TranscriptEditing.makeWordPlan(project: timed, selected: phrase, mode: .keepSelected).applying(to: timed)
        check("Keep selected phrase retains only selected media and words", phraseOnly.duration == t(1)
              && phraseOnly.tracks[0].clips.map(\.sourceStart) == [t(5.8)]
              && CaptionQuery.entries(in: phraseOnly, role: .original).map { $0.clip.title?.text } == ["제가 소개할"])
        var lockedWords = timed
        lockedWords.sequence.tracks[3].isLocked = true
        check("Word selection cannot cut locked music", rejected { _ = try TranscriptEditing.makeWordPlan(project: lockedWords, selected: phrase, mode: .removeSelected).applying(to: lockedWords) } != nil)
        check("A word plan cannot apply to an edited old transcript", rejected { _ = try wordPlan.applying(to: staleText) } != nil)
        var conflict = timed
        conflict.sequence.tracks[2].clips[3].wordTiming?.words[0].end = 0.6
        check("Overlapping retained speech prevents deletion", rejected { _ = try TranscriptEditing.makeWordPlan(project: conflict, selected: phrase, mode: .removeSelected) } != nil)
        var retimed = timed
        retimed.sequence.tracks[2].clips[3].wordTiming?.timeOffset = 0.5
        retimed.sequence.tracks[2].clips[3].wordTiming?.timeScale = 2
        let faster = TranscriptEditing.words(in: retimed, sentenceID: originalID)
        check("Trimmed and sped-up word timing excludes old speech and maps reference to timeline",
              faster.map(\.text) == Array(spoken.dropFirst()) && faster[0].start == t(5.3) && faster[0].end == t(5.5))
        var fasterHistory = EditorHistory(project: timed)
        try fasterHistory.apply(.setRate(trackID: timed.sequence.tracks[0].id,
            clipID: timed.sequence.tracks[0].clips[0].id, rate: PlaybackRate(numerator: 2)))
        let doubleSpeed = fasterHistory.project
        let speedTokens = TranscriptEditing.words(in: doubleSpeed, sentenceID: originalID)
        let speedEdit = try TranscriptEditing.makeWordPlan(project: doubleSpeed,
            selected: [speedTokens[1].id, speedTokens[2].id], mode: .removeSelected)
        let speedSequence = try speedEdit.applying(to: doubleSpeed)
        check("A real two-times speed edit maps chosen words to source and all tracks correctly",
              speedTokens[1].start == t(2.9) && speedSequence.tracks[0].clips.map(\.sourceStart) == [.zero, t(6.8)]
              && CaptionQuery.entries(in: speedSequence, role: .original).map(\.clip)
                 .filter { $0.id == originalID || $0.lineageID == originalID }.map { $0.title?.text } == ["오늘은", "제품은 이것입니다"])
        var adjacent = timed
        adjacent.sequence.tracks[2].clips[3].wordTiming?.words[0].end = 0.413
        adjacent.sequence.tracks[2].clips[3].wordTiming?.words[1].start = 0.413
        let adjacentPlan = try TranscriptEditing.makeWordPlan(project: adjacent, selected: [tokens[1].id], mode: .removeSelected)
        check("A shared subframe boundary never consumes neighbouring speech", adjacentPlan.cuts.first?.start == t(5.713))
        var japanese = timed
        japanese.sequence.tracks[2].clips[3].title?.text = "こんにちは、すぐ帰ります。"
        japanese.sequence.tracks[2].clips[3].wordTiming = CaptionWordTiming(words: [
            CaptionWord(text: "こんにちは", start: 0, end: 0.5), CaptionWord(text: "すぐ", start: 0.5, end: 1),
            CaptionWord(text: "帰ります", start: 1, end: 2.7)])
        let japaneseWords = TranscriptEditing.words(in: japanese, sentenceID: originalID)
        let japaneseEdit = try TranscriptEditing.makeWordPlan(project: japanese, selected: [japaneseWords[1].id], mode: .removeSelected).applying(to: japanese)
        check("Adjacent Japanese words preserve original characters and punctuation without inserting spaces",
              CaptionQuery.entries(in: japaneseEdit, role: .original).map(\.clip).filter { $0.id == originalID || $0.lineageID == originalID }
                  .map { $0.title?.text } == ["こんにちは、","帰ります。"])
        // A translation can be detached from its media but still refer to a source caption.
        // Each surviving translated fragment must point to the matching source piece.
        var detached = timed
        let translationTrack = detached.sequence.tracks.count - 1
        let translationIndex = detached.sequence.tracks[translationTrack].clips.firstIndex {
            $0.captionMetadata?.translatedFrom == originalID
        }!
        detached.sequence.tracks[translationTrack].clips[translationIndex].connection = nil
        let detachedEdit = try TranscriptEditing.makeWordPlan(project: detached, selected: phrase, mode: .removeSelected).applying(to: detached)
        let detachedSources = CaptionQuery.entries(in: detachedEdit, role: .original).map(\.clip)
        let detachedTranslations = CaptionQuery.entries(in: detachedEdit, role: .translation).map(\.clip)
            .filter { $0.title?.text == "Today I will introduce this product" }
        check("Detached translations are rebound to matching changed pieces and hidden for review", detachedTranslations.count == 2 && detachedTranslations.allSatisfy { tr in
            detachedSources.contains { $0.id == tr.captionMetadata?.translatedFrom && $0.start == tr.start && $0.duration == tr.duration } && tr.captionHidden == true
        })
        func shortRange(_ project: Project, _ start: Double, _ end: Double) throws -> Project {
            var result = try TimelineRange.project(project, start: t(start), end: t(end))
            try TranscriptEditing.trimCaptionsForRange(in: &result, original: project, start: t(start), end: t(end))
            return result
        }
        var lockedCaptions = timed
        lockedCaptions.sequence.tracks[2].isLocked = true
        lockedCaptions.sequence.tracks[translationTrack].isLocked = true
        let excerpt = try shortRange(lockedCaptions, 6.45, 7.35)
        let excerptWords = TranscriptEditing.words(in: excerpt, sentenceID: originalID)
        let excerptOriginal = CaptionQuery.entries(in: excerpt.sequence, role: .original).first?.clip
        let excerptTranslation = CaptionQuery.entries(in: excerpt.sequence, role: .translation).first?.clip
        check("Shorts trim measured words at the actual boundaries and start highlights at the new local origin",
              excerptOriginal?.title?.text == "소개할 제품은" && excerptWords.map(\.text) == ["소개할","제품은"]
                && excerptWords.map(\.start) == [.zero, t(0.45)] && excerptWords.map(\.end) == [t(0.35), t(0.85)])
        check("Shorts retain partial translations hidden for review, also for locked source tracks",
              excerptTranslation?.title?.text == "Today I will introduce this product" && excerptTranslation?.captionHidden == true
                && excerptTranslation?.captionMetadata?.translatedFrom == originalID && excerpt.sequence.tracks[2].isLocked
                && CaptionTranslationTracking.state(of: excerptTranslation!, source: excerptOriginal, language: "ko", recipe: nil) == .sourceChanged
                && lockedCaptions.sequence.tracks[2].clips[3].title?.text == spoken.joined(separator: " "))
        let paused = try shortRange(timed, 6.21, 6.28)
        check("A retained inter-word pause has neither an original nor a stale translated caption",
              CaptionQuery.entries(in: paused.sequence).isEmpty && paused.sequence.duration == t(0.07))
        let untimed = try shortRange(timed, 1.25, 2)
        check("Untimed partial captions retain their text without invented word times, partial translations stay hidden",
              untimed.sequence.tracks[2].clips.first?.title?.text == "안녕하세요 여러분" && untimed.sequence.tracks[2].clips.first?.wordTiming == nil
                && untimed.sequence.tracks[translationTrack].clips.first?.captionHidden == true)
        let whole = try shortRange(timed, 5.3, 8.0)
        let wholeSource = whole.sequence.tracks[2].clips[0], wholeTranslation = whole.sequence.tracks[translationTrack].clips[0]
        check("Whole caption and current translation retain words, visibility and freshness after snapshot detachment",
              wholeSource.title?.text == spoken.joined(separator: " ") && wholeTranslation.captionHidden != true
                && CaptionTranslationTracking.state(of: wholeTranslation, source: wholeSource, language: "ko", recipe: nil) == .current)
        var wrongSnapshot = try TimelineRange.project(timed, start: t(6), end: t(7))
        let unchangedSnapshot = wrongSnapshot
        check("A mismatched crop is rejected atomically",
              rejected { try TranscriptEditing.trimCaptionsForRange(in: &wrongSnapshot, original: timed, start: t(6.45), end: t(7.35)) } != nil
                && wrongSnapshot == unchangedSnapshot)
        let excerptURL = root.appendingPathComponent("TranscriptExcerpt.jhcut")
        try ProjectStore.save(excerpt, to: excerptURL)
        check("Reopening an excerpt retains its clipped highlighted words and translation review visibility",
              try ProjectStore.load(from: excerptURL).sequence == excerpt.sequence)
        let wordMovie = root.appendingPathComponent("word-cut.mp4")
        let reopenedWordDoc = try ProjectStore.load(from: wordDoc)
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: reopenedWordDoc, documentURL: wordDoc), to: wordMovie) { _ in }
        let wordPCM = try await AIEditingFixtures.pcm(wordMovie)
        let wordPicture = AVURLAsset(url: wordMovie), sourcePicture = AVURLAsset(url: movie)
        let wordChecks: [(Double, Double)] = [(5.5, 5.5), (6.2, 7.2), (11.2, 12.2)]
        let wordAudioMatches = wordChecks.allSatisfy { AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: wordPCM, at: $0.0)) == AIEditingFixtures.block(atSource: $0.1) }
        let wordFrameErrors = try wordChecks.map { out, src in
            abs(AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(wordPicture, at: out)) - AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(sourcePicture, at: src)))
        }
        check("Actual word-cut export contains mapped picture and audio on both sides of deletion", wordPCM.count == 19 * 48_000 && wordAudioMatches && wordFrameErrors.allSatisfy { $0 < 8 })

        // ---- Rendered output: which source moments survive ----
        let removedOut = root.appendingPathComponent("removed.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: { var p = base; p.sequence = after; return p }()), to: removedOut) { _ in }
        let removedAsset = try await MediaImporter.inspect(url: removedOut)
        check("Exported deletion is 17.7 s with sound", abs(removedAsset.duration.seconds - 17.7) < 0.05 && removedAsset.hasAudio, String(format: "%.3f s", removedAsset.duration.seconds))
        let pcm = try await AIEditingFixtures.pcm(removedOut)
        // (output time, source time) away from cut boundaries
        let probes: [(Double, Double)] = [(1.25, 1.25), (2.3, 2.3), (2.85, 3.45), (5.3, 5.9), (11.2, 11.8), (12.25, 14.55), (17.2, 19.5)]
        let audioMisses = probes.filter { AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: pcm, at: $0.0)) != AIEditingFixtures.block(atSource: $0.1) }
        check("Output audio at seven points comes from the mapped source moments", audioMisses.isEmpty, audioMisses.map { "\($0.0)s" }.joined(separator: ","))
        // Source blocks lying wholly inside the second cut (12.5–14.2 s): 12.5–13.0, 13.0–13.5, 13.5–14.0.
        // Windows that straddle an output cut point (2.6 s, 11.9 s) mix two tones, so they are skipped.
        let goneBlocks = [25, 26, 27]
        let heard = stride(from: 0.2, to: 17.5, by: 0.05).filter { abs($0 - 2.6) > 0.1 && abs($0 - 11.9) > 0.1 }
            .map { AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: pcm, at: $0)) }
        check("The deleted filler moments are not heard anywhere in the output", goneBlocks.allSatisfy { !heard.contains($0) } && heard.count > 300, "blocks \(goneBlocks), sampled \(heard.count)")
        let src = AVURLAsset(url: movie), out = AVURLAsset(url: removedOut)
        var pictureErrors: [Double] = []
        for (o, s) in probes {
            let a = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(out, at: o)), b = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(src, at: s))
            pictureErrors.append(abs(a - b))
        }
        check("Output picture at the same seven points matches the mapped source frames", pictureErrors.allSatisfy { $0 < 8 }, pictureErrors.map { String(format: "%.1f", $0) }.joined(separator: " "))
        let keptOut = root.appendingPathComponent("kept.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: { var p = base; p.sequence = kept; return p }()), to: keptOut) { _ in }
        let keptPCM = try await AIEditingFixtures.pcm(keptOut)
        let keptProbes: [(Double, Double)] = [(0.5, 1.4), (2.0, 5.6), (4.2, 7.8), (6.0, 15.6), (7.7, 17.3)]
        let keptMisses = keptProbes.filter { AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: keptPCM, at: $0.0)) != AIEditingFixtures.block(atSource: $0.1) }
        let keptDuration = try await MediaImporter.inspect(url: keptOut).duration.seconds
        check("Keep-only output plays the three kept sentences in order", keptMisses.isEmpty && abs(keptDuration - 8) < 0.05, keptMisses.map { "\($0.0)s" }.joined(separator: ","))

        // ---- Editor flow (the window's own model) ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: base)
        check("Editor lists the same sentences", model.transcriptSentences.map(\.id) == sentences.map(\.id))
        model.productivityBusy = true
        check("While another task runs the edit is refused and nothing changes", !model.applyTranscriptCut(selected: fillers, mode: .removeSelected, includePauses: true) && model.project == base && model.error != nil)
        model.productivityBusy = false; model.error = nil
        check("Empty selection is refused with guidance", !model.applyTranscriptCut(selected: [], mode: .removeSelected, includePauses: true) && model.error != nil); model.error = nil
        model.seek(15)
        let appliedThroughEditor = model.applyTranscriptCut(selected: fillers, mode: .removeSelected, includePauses: true)
        // New fragments get fresh IDs, so compare what the user sees: positions, source ranges, text.
        func signature(_ sequence: JHCutCore.Sequence) -> [String] {
            sequence.tracks.flatMap { track in track.clips.map { "\(track.name)|\($0.start)|\($0.duration)|\($0.sourceStart)|\($0.title?.text ?? "")" } } + [String(describing: sequence.markers?.map(\.time))]
        }
        check("Applying deletes the fillers as one edit", appliedThroughEditor && signature(model.project.sequence) == signature(after) && model.history.memoryUsage.undoCount == 1, model.message)
        let appliedSequence = model.project.sequence
        check("Playhead moves with the content it was on", abs(model.playhead - 12.7) < 0.05, String(format: "%.2f", model.playhead))
        check("Message states count and removed seconds", model.message.contains("2") && model.message.contains("2.30"), model.message)
        model.undo(); check("Editor Undo restores everything", model.project == base)
        model.redo(); check("Editor Redo re-applies the identical edit", model.project.sequence == appliedSequence)
        let document = root.appendingPathComponent("Transcript.jhcut")
        try ProjectStore.save(model.project, to: document)
        check("Save and reopen keep the edited sequence", try ProjectStore.load(from: document).sequence == model.project.sequence)
        model.history = EditorHistory(project: base)
        check("Keep mode through the editor", model.applyTranscriptCut(selected: keep, mode: .keepSelected, includePauses: true) && model.project.sequence.duration == t(8), model.message)
        check("Source media file is byte-identical", try await FileIdentity.sha256(movie) == sourceHash)

        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("TRANSCRIPT_EDITING_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
