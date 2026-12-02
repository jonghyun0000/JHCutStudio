import AppKit
import AVFoundation
import Foundation
import JHCutCore

/// Synthetic known word boundaries over a time-coded picture and a changing tone.
/// Traverses the same plan/apply methods as the inspector, then decodes saved edits.
@main struct WordTranscriptEditorProbe {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/WordTranscriptEditor")
        var results: [[String: String]] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name) \(detail)")
            results.append(["test": name, "status": ok ? "passed" : "failed", "detail": detail])
        }
        let words = ["one", "two", "three", "four", "five", "six"]
        let releasedProject = CommandLine.arguments.dropFirst(2).first
        let original: URL
        if let releasedProject {
            original = URL(fileURLWithPath: releasedProject).standardizedFileURL
        } else {
            original = try await makeTranslationFixture(in: root, words: words)
        }
        let movie = original.deletingLastPathComponent().appendingPathComponent("coded-source.mov")
        let originalHash = try await FileIdentity.sha256(movie)
        let documentHash = try await FileIdentity.sha256(original)

        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("recovery")),
                                exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.reportsDirectory = root.appendingPathComponent("reports")
        model.backupRoot = root.appendingPathComponent("backups")
        model.generatedMediaRoot = root.appendingPathComponent("generated")
        model.load(original)
        func settle() async throws {
            for _ in 0..<2000 {
                if !model.isBuilding && !model.isLiveRendering { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw ProjectError("Editor build timed out")
        }
        try await settle()
        let baseline = model.project
        check("The sample opens with its own media and a playable six-second timeline", model.documentURL == original &&
              model.plan != nil && baseline.sequence.duration == MediaTime(6, 1) && baseline.assets.count == 1 &&
              URL(fileURLWithPath: baseline.assets[0].path).resolvingSymlinksInPath() == movie.resolvingSymlinksInPath())
        let available = TranscriptEditing.words(in: baseline)
        guard available.map(\.text) == words else { throw ProjectError("Missing or misordered measured words") }
        let ids = Set(available[2...3].map(\.id))
        let removal = try model.transcriptWordPlan(selected: ids, mode: .removeSelected).get()
        let keep = try model.transcriptWordPlan(selected: ids, mode: .keepSelected).get()
        check("Middle phrase preview is one exact interval and does not edit", removal.cuts == [TimelineCut(start: MediaTime(2,1), end: MediaTime(4,1))] && model.history.memoryUsage.undoCount == 0)
        model.isExporting = true
        check("Busy document refuses the reviewed edit", !model.applyTranscriptWordPlan(removal, selectedCount: ids.count) && model.project == baseline)
        model.isExporting = false
        model.playFromTranscriptCut(removal.cuts[0], plan: removal)
        check("Audition starts playback near the reviewed cut without editing", model.playing && abs(model.playhead - 1.75) <= model.frameStep && !model.history.canUndo)
        model.pausePlayback()
        model.seek(5)
        check("Apply maps playhead and creates one history entry", model.applyTranscriptWordPlan(removal, selectedCount: ids.count) && model.history.memoryUsage.undoCount == 1 && abs(model.playhead - 3) <= model.frameStep)
        let edited = model.project
        check("Word indices from a reviewed older project cannot remove more footage", !model.applyTranscriptWordPlan(keep, selectedCount: ids.count) && model.project == edited && model.history.memoryUsage.undoCount == 1)
        let originals = CaptionQuery.entries(in: edited.sequence, role: .original).map(\.clip).sorted { $0.start < $1.start }
        let translations = CaptionQuery.entries(in: edited.sequence, role: .translation).map(\.clip)
        check("Fragments retain exact words and measured highlight bounds", originals.compactMap { $0.title?.text } == ["one two","five six"] && TranscriptEditing.words(in: edited).map(\.text) == ["one","two","five","six"] && TranscriptEditing.words(in: edited).map { $0.start.seconds } == [0,1,2,3])
        if releasedProject != nil {
            check("The released original-only example produces no translation track", translations.isEmpty &&
                  CaptionQuery.entries(in: baseline.sequence, role: .translation).isEmpty)
        } else {
            check("Linked translation fragments require review", translations.count == originals.count && translations.allSatisfy { translated in
                guard let source = CaptionTranslationTracking.source(for: translated, in: edited.sequence) else { return false }
                return translated.captionHidden == true && source.start == translated.start && source.duration == translated.duration &&
                    CaptionTranslationTracking.automaticState(of: translated, source: source, language: "en", recipe: nil) != .current
            })
        }
        model.undo()
        check("One Undo restores source, captions, translations and their word timing", model.project == baseline && !model.history.canUndo)
        model.redo()
        check("Redo restores identical fragment identities", model.project == edited)
        let document = root.appendingPathComponent("Word edit.jhcut")
        model.save(to: document)
        model.load(document)
        try await settle()
        check("Saved word edit reopens with matching sequence and new history", model.project.sequence == edited.sequence && !model.dirty && !model.history.canUndo && model.documentURL == document)

        func exportAndCheck(_ name: String, expectedDuration: Double, sourceAt: (Double) -> Double) async throws {
            let reopened = model.project
            let output = root.appendingPathComponent(name + ".mp4")
            try model.enqueueExport(QueuedExport(project: reopened, baseURL: model.mediaBaseURL, url: output,
                                               codec: .h264, bitRate: 4_000_000, captionScope: model.currentCaptionScope))
            await model.exportTask?.value
            let decoded = try await MediaInspection.decode(output)
            check("\(name) decodes every H.264 frame and AAC audio", decoded.frameCount == Int(expectedDuration * 30) &&
                  decoded.monotonic && abs(decoded.videoEndSeconds - expectedDuration) < 0.002 &&
                  decoded.width == 320 && decoded.height == 180 && decoded.videoCodec == "avc1" &&
                  ["aac ", "mp4a"].contains(decoded.audioCodec), "frames=\(decoded.frameCount) end=\(decoded.videoEndSeconds)")
            let result = try await MediaImporter.inspect(url: output)
            let pcm = try await AIEditingFixtures.pcm(output)
            let out = AVURLAsset(url: output), input = AVURLAsset(url: movie)
            var matches = true
            for timeline in stride(from: 0.25, to: expectedDuration, by: 0.5) {
                let source = sourceAt(timeline)
                let expectedBlock = AIEditingFixtures.block(atSource: source)
                let actualBlock = AIEditingFixtures.blockFromFrequency(AIEditingFixtures.frequency(in: pcm, at: timeline))
                let outputLuma = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(out, at: timeline))
                let sourceLuma = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(input, at: source))
                matches = matches && actualBlock == expectedBlock && abs(outputLuma - sourceLuma) < 8
            }
            check("\(name) exported audio and picture match each retained half-second", matches)
            check("\(name) exported duration and PCM length", result.duration.seconds == expectedDuration && pcm.count == Int(expectedDuration * 48_000))
        }
        try await exportAndCheck("Removed phrase", expectedDuration: 4) { $0 < 2 ? $0 : $0 + 2 }
        model.load(original)
        try await settle()
        let keepCurrent = try model.transcriptWordPlan(selected: ids, mode: .keepSelected).get()
        check("Keep leaves the selected phrase on the timeline", model.applyTranscriptWordPlan(keepCurrent, selectedCount: ids.count) && TranscriptEditing.words(in: model.project).map(\.text) == ["three","four"])
        let kept = root.appendingPathComponent("Kept words.jhcut")
        model.save(to: kept)
        model.load(kept)
        try await settle()
        try await exportAndCheck("Kept phrase", expectedDuration: 2) { $0 + 2 }
        let afterHash = try await FileIdentity.sha256(movie)
        let afterDocumentHash = try await FileIdentity.sha256(original)
        check("Original media and example document remain byte-identical", originalHash == afterHash && documentHash == afterDocumentHash)
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        let failures = results.filter { $0["status"] != "passed" }.count
        print("WORD_TRANSCRIPT_EDITOR_RESULT checks=\(results.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }

    @MainActor private static func makeTranslationFixture(in root: URL, words: [String]) async throws -> URL {
        let movie = root.appendingPathComponent("coded-source.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: 6)
        let asset = try await MediaImporter.inspect(url: movie)
        let parent = Clip(name: "Time-coded source", assetID: asset.id, duration: MediaTime(6, 1))
        var style = Title(text: "", fontSize: 15, x: 0.5, y: 0.7, style: TextStyle())
        style.style?.highlightHex = "FFE55B"
        let cue = CaptionCue(start: .zero, duration: parent.duration, text: words.joined(separator: " "))
        var caption = CaptionEditing.automaticClips(cues: [cue], source: parent, style: style)[0]
        caption.captionMetadata = CaptionMetadata(language: "en", originalLanguage: "en", originalText: cue.text, generatedText: cue.text)
        caption.wordTiming = CaptionWordTiming(words: words.enumerated().map { CaptionWord(text: $1, start: Double($0), end: Double($0 + 1)) })
        var translation = try CaptionTranslationEditing.translated(caption, text: "하나 둘 셋 넷 다섯 여섯", sourceLanguage: "en", targetLanguage: "ko", bilingual: false)
        translation.captionMetadata?.translationRevision = CaptionTranslationTracking.revision(for: caption, language: "en", recipe: String(repeating: "a", count: 64))
        var project = Project(name: "Word edit fixture")
        project.assets = [asset]
        project.sequence.width = 320
        project.sequence.height = 180
        project.sequence.tracks[0].clips = [parent]
        project.sequence.tracks[2].clips = [caption]
        project.sequence.tracks.append(Track(name: "Translation", kind: .title, clips: [translation]))
        let original = root.appendingPathComponent("Word timing sample.jhcut")
        try ProjectStore.save(project, to: original)
        return original
    }
}
