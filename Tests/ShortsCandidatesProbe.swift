import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U3 shorts candidates: measured signals, sentence-aligned windows, ranking against a known “highlight”,
/// reasons, limits, vertical versions with independent identities, editor flow, and an exported short.
@main struct ShortsCandidatesProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    nonisolated(unsafe) static var root = URL(fileURLWithPath: "/")
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/ShortsCandidatesProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
        func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

        // ---- A two-minute talk: sparse start, a dense loud stretch with a keyword and scene changes, a long silence ----
        let movie = root.appendingPathComponent("talk.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: 120, scenes: [40, 44, 48, 52], silence: [(62, 85)], loud: [(40, 42), (50, 52)])
        let asset = try await MediaImporter.inspect(url: movie)
        let signals = try await ShortsFinder.analyze(url: movie, sourceStart: .zero, duration: t(120))
        metrics["signals.loudnessBlocks"] = signals.loudnessDBFS.count
        metrics["signals.sceneChanges"] = signals.sceneChanges.map(\.seconds)
        metrics["signals.events"] = signals.soundEvents.isEmpty ? "unavailable" : "\(signals.soundEvents.count) blocks, max \(signals.soundEvents.max() ?? 0)"
        check("Loudness is measured for every half second", signals.loudnessDBFS.count == 240)
        let normal = signals.loudnessDBFS[20], strong = signals.loudnessDBFS[81], silent = signals.loudnessDBFS[140]
        check("Loud, normal and silent stretches measure as such", strong - normal > 8 && strong - normal < 11 && silent <= -100, String(format: "normal %.1f, loud %.1f, silent %.1f dBFS", normal, strong, silent))
        check("Scene changes are measured with the signals", signals.sceneChanges.map(\.seconds) == [40, 44, 48, 52], "\(signals.sceneChanges.map(\.seconds))")
        check("Sound-event confidences are in 0…1 per half second (or the classifier is reported missing)", signals.soundEvents.isEmpty || (signals.soundEvents.count == 240 && signals.soundEvents.allSatisfy { (0...1).contains($0) }))

        func project(captions: Bool) throws -> Project {
            var p = Project(name: "쇼츠"); p.sequence.width = 1920; p.sequence.height = 1080; p.assets = [asset]
            let clip = Clip(name: "긴 영상", assetID: asset.id, duration: t(120))
            p.sequence.tracks[0].clips = [clip]
            guard captions else { return p }
            var cues: [(Double, Double, String)] = [(2, 5, "안녕하세요"), (12, 15, "오늘 준비한 이야기입니다"), (22, 25, "잠시 후에 시작할게요")]
            var start = 30.0
            let dense = ["이번 신제품을 소개합니다", "지금 할인 중입니다", "가장 큰 장점은 배터리", "하루 종일 쓸 수 있어요", "화면도 아주 밝습니다", "할인은 이번 주까지예요", "카메라도 좋아졌어요", "밤에도 선명하게 찍힙니다", "가격은 정말 착합니다", "꼭 확인해 보세요"]
            for text in dense { cues.append((start, start + 2.7, text)); start += 3.0 }
            cues += [(87, 89, "다시 시작합니다"), (92, 96, "질문을 받아 볼게요"), (98, 102, "첫 번째 질문입니다"), (104, 108, "좋은 질문 감사합니다"), (110, 114, "다음 질문입니다"), (115, 119, "오늘은 여기까지입니다")]
            p.sequence.tracks[2].clips = CaptionEditing.automaticClips(cues: cues.map { CaptionCue(start: t($0.0), duration: t($0.1 - $0.0), text: $0.2) }, source: clip, style: Title(text: "", fontSize: 56))
            try ProjectValidator.validate(p)
            return p
        }
        let base = try project(captions: true)
        let clipID = base.sequence.tracks[0].clips[0].id
        let options = ShortsOptions(targetSeconds: 30, count: 3, keywords: ["할인"])
        let candidates = try ShortsFinder.candidates(project: base, clipID: clipID, signals: signals, options: options)
        metrics["candidates"] = candidates.map { ["start": $0.timelineStart.seconds, "end": $0.timelineEnd.seconds, "score": $0.score, "reasons": "\($0.reasons)"] }
        let best = candidates.first
        let overlap = best.map { max(0, min($0.timelineEnd.seconds, 60) - max($0.timelineStart.seconds, 30)) / 30 } ?? 0
        check("The dense, loud stretch with the keyword ranks first", overlap >= 0.8, candidates.map { String(format: "%.1f–%.1f s (%.3f)", $0.timelineStart.seconds, $0.timelineEnd.seconds, $0.score) }.joined(separator: ", "))
        check("Its reasons name speech, the keyword twice, loud moments and scene changes",
              best.map { b in b.reasons.contains { if case .speech(let p) = $0 { return p >= 80 }; return false } && b.reasons.contains(.keyword(word: "할인", count: 2))
                && b.reasons.contains { if case .loudMoments = $0 { return true }; return false } && b.reasons.contains { if case .sceneChanges(let n) = $0 { return n >= 3 }; return false } } ?? false,
              best.map { "\($0.reasons)" } ?? "")
        check("Its title suggestion is its first sentence", best.map { b in b.firstSentence == TranscriptEditing.sentences(in: base).first { $0.start == b.timelineStart }?.text } == true, best?.firstSentence ?? "")
        let sentenceStarts = Set(TranscriptEditing.sentences(in: base).map(\.start)), sentenceEnds = Set(TranscriptEditing.sentences(in: base).map(\.end))
        check("Every candidate starts and ends on a sentence boundary", candidates.allSatisfy { sentenceStarts.contains($0.timelineStart) && sentenceEnds.contains($0.timelineEnd) })
        check("Every candidate is 15–60 s and at most the requested count", candidates.count <= 3 && !candidates.isEmpty && candidates.allSatisfy { (15...60).contains($0.duration.seconds) })
        check("Candidates overlap each other by at most a quarter", candidates.indices.allSatisfy { i in candidates.indices.allSatisfy { j in
            i == j || max(0, min(candidates[i].timelineEnd.seconds, candidates[j].timelineEnd.seconds) - max(candidates[i].timelineStart.seconds, candidates[j].timelineStart.seconds)) <= 0.25 * min(candidates[i].duration.seconds, candidates[j].duration.seconds) + 1e-9 } })
        check("Candidates are ranked by score", zip(candidates, candidates.dropFirst()).allSatisfy { $0.score >= $1.score })
        let quietOnes = candidates.filter { $0.timelineStart.seconds < 85 && $0.timelineEnd.seconds > 62 }
        check("A window over the long silence is flagged as quiet and ranks below the highlight", quietOnes.allSatisfy { c in c.reasons.contains { if case .quiet = $0 { return true }; return false } && c.score < (best?.score ?? 0) })
        let noKeyword = try ShortsFinder.candidates(project: base, clipID: clipID, signals: signals, options: ShortsOptions(targetSeconds: 30, count: 3))
        check("Without keywords the reasons do not invent one", noKeyword.allSatisfy { !$0.reasons.contains { if case .keyword = $0 { return true }; return false } })
        let shorter = try ShortsFinder.candidates(project: base, clipID: clipID, signals: signals, options: ShortsOptions(targetSeconds: 15, minimumSeconds: 15, maximumSeconds: 60, count: 5))
        check("A 15 s target gives windows of 15–22.5 s (70–150 % of the target, inside the limits)", !shorter.isEmpty && shorter.allSatisfy { $0.duration.seconds >= 15 && $0.duration.seconds <= 22.5 }, shorter.map { String(format: "%.1f", $0.duration.seconds) }.joined(separator: " "))
        let bare = try project(captions: false)
        let gridded = try ShortsFinder.candidates(project: bare, clipID: bare.sequence.tracks[0].clips[0].id, signals: signals, options: ShortsOptions(targetSeconds: 30, count: 3))
        check("Without captions windows use whole seconds and avoid the silence", !gridded.isEmpty && gridded.allSatisfy { $0.timelineStart.seconds.rounded() == $0.timelineStart.seconds && abs($0.duration.seconds - 30) < 0.001 } && gridded.first.map { $0.timelineEnd.seconds <= 62 || $0.timelineStart.seconds >= 85 } == true,
              gridded.map { String(format: "%.0f–%.0f", $0.timelineStart.seconds, $0.timelineEnd.seconds) }.joined(separator: " "))
        var refusals = 0
        for bad in [ShortsOptions(targetSeconds: 10, minimumSeconds: 15), ShortsOptions(count: 0), ShortsOptions(maximumSeconds: 500)] {
            do { _ = try ShortsFinder.candidates(project: base, clipID: clipID, signals: signals, options: bad) } catch { refusals += 1 }
        }
        let partial = ShortsSignals(sourceStart: t(10), duration: t(20), loudnessDBFS: Array(repeating: -20, count: 40))
        do { _ = try ShortsFinder.candidates(project: base, clipID: clipID, signals: partial, options: options) } catch { refusals += 1 }
        check("Inconsistent lengths, zero count, and signals that do not cover the clip are refused", refusals == 4, "\(refusals)/4")

        // ---- Vertical version ----
        guard let first = best else { finish(rows); return }
        let short = try ShortsFinder.shortSequence(project: base, candidate: first, name: "쇼츠 1")
        check("The short is 1080×1920 and exactly the candidate length", short.width == 1080 && short.height == 1920 && short.duration == first.duration)
        let main = short.tracks[0].clips
        check("Its footage starts at the candidate's source time and fills the vertical frame", main.count == 1 && main[0].sourceStart == first.sourceStart && main[0].start == .zero && main[0].transform.fill)
        let shortCaptions = CaptionQuery.entries(in: short, role: .original).map(\.clip)
        let expected = TranscriptEditing.sentences(in: base).filter { $0.start >= first.timelineStart && $0.end <= first.timelineEnd }
        check("Its captions are the sentences inside, moved to start at zero", shortCaptions.map { $0.title?.text ?? "" } == expected.map(\.text) && shortCaptions.first?.start == (expected.first!.start - first.timelineStart))
        let baseIDs = Set(base.sequence.tracks.flatMap(\.clips).map(\.id) + base.sequence.tracks.map(\.id))
        check("All of its tracks and clips have new identities", Set(short.tracks.flatMap(\.clips).map(\.id) + short.tracks.map(\.id)).isDisjoint(with: baseIDs) && short.id != base.sequence.id)

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: base)
        model.selectedClipID = clipID; model.selectedClipIDs = [clipID]
        model.analyzeShorts()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Editor analysis covers the selected clip and changes nothing", model.shortsAnalysisCoversSelection && model.project == base, model.message)
        guard case .success(let editorCandidates) = model.shortsCandidates(options: options), editorCandidates.count >= 2 else { check("Editor offers candidates", false); finish(rows); return }
        check("Editor candidates equal the direct computation", editorCandidates.map(\.timelineStart) == candidates.map(\.timelineStart))
        check("Making two shorts is one edit that opens the first", model.createShorts(Array(editorCandidates.prefix(2))) && model.history.memoryUsage.undoCount == 1
              && model.project.sequence.width == 1080 && model.project.sequence.height == 1920 && model.project.derivedSequences?.count == 2, model.message)
        let opened = model.project.sequence
        check("The opened short is the earlier of the two and the original is kept as a version", opened.duration == editorCandidates.prefix(2).min(by: { $0.timelineStart < $1.timelineStart })!.duration
              && model.project.derivedSequences?.contains(where: { $0.id == base.sequence.id }) == true)
        let document = root.appendingPathComponent("Shorts.jhcut"); try ProjectStore.save(model.project, to: document)
        let reopened = try ProjectStore.load(from: document)
        check("Save and reopen keep the shorts and the original", reopened.sequence == model.project.sequence && reopened.derivedSequences == model.project.derivedSequences)
        model.undo(); check("One Undo removes both shorts and returns to the original", model.project == base)
        model.redo()
        let output = root.appendingPathComponent("short.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: model.project), to: output) { _ in }
        let exported = try await MediaImporter.inspect(url: output)
        check("The exported short has the vertical size and the candidate length", exported.width == 1080 && exported.height == 1920 && abs(exported.duration.seconds - opened.duration.seconds) < 0.05,
              String(format: "%d×%d %.2f s", exported.width, exported.height, exported.duration.seconds))
        let pcm = try await AIEditingFixtures.pcm(output)
        let openedSource = model.project.sequence.tracks[0].clips[0].sourceStart.seconds
        let probes = [1.25, 6.25, 12.25]
        let misses = probes.filter { AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: pcm, at: $0)) != AIEditingFixtures.block(atSource: openedSource + $0) }
        check("Its sound comes from the candidate's source range", misses.isEmpty, "source start \(openedSource) s; misses \(misses)")
        try await verifyTranscriptShort(asset: asset, check: check)
        finish(rows)
    }

    @MainActor static func verifyTranscriptShort(asset: MediaAsset, check: (String, Bool, String) -> Void) async throws {
        var source = Clip(name: "2x trimmed footage", assetID: asset.id, start: MediaTime(3,1),
                          sourceStart: MediaTime(20,1), duration: MediaTime(4,1))
        source.playbackRate = PlaybackRate(numerator: 2)
        let words = ["before", "two", "three", "after"]
        let cue = CaptionCue(start: MediaTime(20,1), duration: MediaTime(8,1), text: words.joined(separator: " "))
        var caption = CaptionEditing.automaticClips(cues: [cue], source: source, style: Title(text: "", fontSize: 18))[0]
        caption.wordTiming = CaptionWordTiming(words: words.enumerated().map {
            CaptionWord(text: $1, start: Double($0), end: Double($0 + 1))
        })
        var project = Project(name: "Transcript short")
        project.assets = [asset]
        project.sequence.width = 320
        project.sequence.height = 180
        project.sequence.tracks[0].clips = [source]
        project.sequence.tracks[2].clips = [caption]
        let baseURL = root.appendingPathComponent("Trimmed source.jhcut")
        try ProjectStore.save(project, to: baseURL)
        let editor = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("phrase-recovery")),
                                 exportHistoryURL: root.appendingPathComponent("phrase-journal.json"))
        editor.backupRoot = root.appendingPathComponent("phrase-backups")
        editor.load(baseURL)
        for _ in 0..<2000 {
            if !editor.isBuilding && !editor.isLiveRendering { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let baseline = editor.project
        let tokens = TranscriptEditing.words(in: baseline)
        guard tokens.count == 4 else { throw ProjectError("Expected four measured fixture words") }
        let nonadjacent = Set([tokens[0].id, tokens[2].id])
        check("Unrelated words cannot silently include the skipped word",
              (try? ShortsFinder.transcriptCandidate(project: baseline, words: nonadjacent)) == nil, "")
        let candidate = try editor.transcriptShortCandidate(Set(tokens[1...2].map(\.id)))
        let frame = baseline.sequence.frameRate.time(forFrame: 1)
        check("Selected words map through timeline trim and 2x speed", candidate.clipID == source.id &&
              candidate.timelineStart == MediaTime(4,1) && candidate.timelineEnd == MediaTime(6,1) &&
              candidate.sourceStart == MediaTime(22,1) && candidate.sourceEnd == MediaTime(26,1), "")
        let left = try editor.nudgeShortsCandidate(candidate, boundary: .start, forward: true)
        let reviewed = try editor.nudgeShortsCandidate(left, boundary: .end, forward: false)
        let sourceFrame = try frame.scaled(numerator: 2, denominator: 1)
        check("Both handles advance exactly one timeline frame and two source frames",
              reviewed.timelineStart == candidate.timelineStart + frame && reviewed.timelineEnd == candidate.timelineEnd - frame &&
              reviewed.sourceStart == candidate.sourceStart + sourceFrame && reviewed.sourceEnd == candidate.sourceEnd - sourceFrame, "")
        var ntsc = baseline
        ntsc.sequence.frameRate = FrameRate(numerator: 30_000, denominator: 1001)
        let ntscPhrase = try ShortsFinder.transcriptCandidate(project: ntsc, words: Set(tokens[1...2].map(\.id)))
        let ntscStart = try ShortsFinder.nudged(ntscPhrase, project: ntsc, boundary: .start, forward: true)
        check("NTSC boundary controls use the rational sequence frame rate",
              ntscStart.timelineStart - ntscPhrase.timelineStart == MediaTime(1001,30_000) &&
              ntscStart.sourceStart - ntscPhrase.sourceStart == MediaTime(1001,15_000), "")
        let full = try ShortsFinder.transcriptCandidate(project: baseline, words: Set(tokens.map(\.id)))
        check("Expanding either handle beyond the trimmed footage is refused",
              (try? ShortsFinder.nudged(full, project: baseline, boundary: .start, forward: false)) == nil &&
              (try? ShortsFinder.nudged(full, project: baseline, boundary: .end, forward: true)) == nil, "")
        var changed = baseline
        changed.sequence.tracks[0].clips[0].volume = 0.5
        check("An edit within the same timeline invalidates the reviewed range",
              (try? ShortsFinder.shortSequence(project: changed, candidate: reviewed, name: "stale")) == nil, "")
        editor.selectClip(caption.id)
        check("A changed clip selection refuses the reviewed short", !editor.createShorts([reviewed]) && editor.project == baseline, "")
        editor.selectClip(source.id)
        editor.previewShortsCandidate(reviewed)
        check("Loop preview uses both edited edges without changing the project", editor.playing && editor.loopEnabled &&
              editor.loopStart == reviewed.timelineStart.seconds && editor.loopEnd == reviewed.timelineEnd.seconds && editor.project == baseline, "")
        editor.pausePlayback()
        check("Create one independent 9:16 version in a single Undo step",
              editor.createShorts([reviewed]) && editor.history.memoryUsage.undoCount == 1 &&
              editor.project.sequence.width == 1080 && editor.project.sequence.height == 1920, "")
        let result = editor.project
        let picture = result.sequence.tracks[0].clips.first
        let texts = CaptionQuery.entries(in: result.sequence, role: .original).map { $0.clip.title?.text }
        check("The version retains the adjusted media range, rate and only the two spoken words",
              picture?.sourceStart == reviewed.sourceStart && picture?.sourceDuration == reviewed.sourceEnd - reviewed.sourceStart &&
              picture?.playbackRate == source.playbackRate && texts == ["two three"] &&
              result.sequence.duration == reviewed.duration && TranscriptEditing.words(in: result).map(\.text) == ["two", "three"], "")
        let document = root.appendingPathComponent("Reviewed phrase.jhcut")
        editor.save(to: document)
        let reopened = try ProjectStore.load(from: document)
        let output = root.appendingPathComponent("Reviewed phrase.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: reopened, documentURL: document), to: output) { _ in }
        let media = try await MediaImporter.inspect(url: output)
        check("Reopened edited phrase exports a vertical movie to the reviewed frame",
              media.width == 1080 && media.height == 1920 && media.hasAudio && media.duration == reviewed.duration, "")
        editor.undo()
        check("Undo restores the full source sequence and word timing", editor.project == baseline, "")
    }

    static func finish(_ unused: [[String: Any]] = []) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("SHORTS_CANDIDATES_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
