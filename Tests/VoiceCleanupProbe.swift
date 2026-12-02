import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U7 voice cleanup: Apple voice isolation on synthetic speech + noise — delay found and removed (lip-sync), noise in
/// pauses reduced, speech kept, the cleaned file aligned to the source timeline, the editor flow (separate + use the
/// cleaned copy in one Undo), generated-media record, cancellation, and the exported movie.
@main struct VoiceCleanupProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    static func speech(_ root: URL) throws -> [Float] {
        let aiff = root.appendingPathComponent("speech.aiff")
        let say = Process(); say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Yuna", "-o", aiff.path, "안녕하세요. 오늘은 새로 나온 카메라를 소개해 드리겠습니다. 화질이 정말 좋고, 가격도 착합니다."]
        let sayStatus = try ProbeSpeech.run(say)
        guard sayStatus == 0 else { throw ProjectError("system TTS voice Yuna is required for this suite") }
        let file = try AVAudioFile(forReading: aiff)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let converter = AVAudioConverter(from: file.processingFormat, to: target)!
        let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!; try file.read(into: input)
        let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(file.length) * 48_000 / file.processingFormat.sampleRate) + 4096)!
        var fed = false; var error: NSError?
        converter.convert(to: output, error: &error) { _, status in if fed { status.pointee = .endOfStream; return nil }; fed = true; status.pointee = .haveData; return input }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))).map { $0 * 0.8 }
    }

    static func correlation(_ x: [Float], _ y: [Float], lag: Int, from a: Int, to b: Int) -> Double {
        var xy = 0.0, xx = 0.0, yy = 0.0
        for i in a..<b { let j = i + lag; guard j >= 0, j < y.count, i < x.count else { continue }; xy += Double(x[i] * y[j]); xx += Double(x[i] * x[i]); yy += Double(y[j] * y[j]) }
        return xy / max(1e-12, (xx * yy).squareRoot())
    }
    static func bestLag(_ x: [Float], _ y: [Float], from a: Int, to b: Int, search: Int) -> (Int, Double) {
        var best = (0, -1.0)
        for lag in -search...search { let c = correlation(x, y, lag: lag, from: a, to: b); if c > best.1 { best = (lag, c) } }
        return best
    }
    static func db(_ x: [Float], _ a: Int, _ b: Int) -> Double {
        var s = 0.0; for i in max(0, a)..<min(x.count, b) { s += Double(x[i] * x[i]) }
        return 10 * log10(max(1e-12, s / Double(max(1, min(x.count, b) - max(0, a)))))
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/VoiceCleanupProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        check("Apple voice isolation is available on this Mac", VoiceIsolation.isAvailable)
        guard VoiceIsolation.isAvailable else { finish(root); return }

        // ---- Noisy talk: 2 s quiet, speech, 2 s quiet; white noise and 120 Hz hum throughout ----
        let words = try speech(root)
        let pad = 96_000
        let clean = [Float](repeating: 0, count: pad) + words + [Float](repeating: 0, count: pad)
        var noisy = clean
        var generator = SystemRandomNumberGenerator()
        for i in noisy.indices { noisy[i] += Float.random(in: -1...1, using: &generator) * 0.12 + 0.04 * Float(sin(2 * .pi * 120 * Double(i) / 48_000)) }
        let seconds = Double(noisy.count) / 48_000
        let wav = root.appendingPathComponent("noisy.wav")
        do {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: wav, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(noisy.count))!; buffer.frameLength = AVAudioFrameCount(noisy.count)
            for i in noisy.indices { buffer.floatChannelData![0][i] = noisy[i] }
            try file.write(from: buffer)
            if #available(macOS 15.0, *) { file.close() }   // finalise the header before the file is read back
        }
        let video = root.appendingPathComponent("picture.mp4")
        try await AIEditingFixtures.writeVideo(video, seconds: seconds, fps: 30, width: 320, height: 180, scenes: [], flashes: [], fades: [])
        let movie = root.appendingPathComponent("talk.mov")
        do {
            let composition = AVMutableComposition()
            // Keep the assets alive: a track does not retain its asset.
            let videoAsset = AVURLAsset(url: video), audioAsset = AVURLAsset(url: wav)
            let v = try await videoAsset.loadTracks(withMediaType: .video)[0], a = try await audioAsset.loadTracks(withMediaType: .audio)[0]
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds - 0.05, preferredTimescale: 48_000))
            try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: v, at: .zero)
            try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: a, at: .zero)
            let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
            export.outputURL = movie; export.outputFileType = .mov
            await export.export()
            guard export.status == .completed else { throw export.error ?? ProjectError("mux") }
            withExtendedLifetime((videoAsset, audioAsset)) {}
        }

        // ---- Core ----
        let start = 0.5, length = seconds - 1.0
        let cleanedURL = root.appendingPathComponent("cleaned.mov")
        // Full strength first: what the unit itself does.
        let report = try await VoiceIsolation.process(url: movie, sourceStart: t(start), duration: t(length), destination: cleanedURL, options: VoiceCleanupOptions(strength: 1))
        metrics["report"] = ["delaySamples": report.delaySamples, "measured": report.delayMeasured, "correlation": report.correlation, "gainDB": report.gainDB]
        check("The unit's hidden delay is measured from the audio itself", report.delayMeasured && abs(report.delaySamples - VoiceIsolation.fallbackDelay) <= 96, "\(report.delaySamples) samples, correlation \(String(format: "%.3f", report.correlation))")
        let cleanedAsset = try await MediaImporter.inspect(url: cleanedURL)
        check("The cleaned file keeps the source timeline (empty start, ends where the range ends)", abs(cleanedAsset.duration.seconds - (start + length)) < 0.03 && cleanedAsset.kind == .audio, String(format: "%.3f s", cleanedAsset.duration.seconds))
        let out = try await AIEditingFixtures.pcm(cleanedURL)
        let speechStart = pad, speechEnd = pad + words.count
        let (lag, similarity) = bestLag(clean, out, from: speechStart, to: speechEnd, search: 96)
        let (_, noisySimilarity) = bestLag(clean, noisy, from: speechStart, to: speechEnd, search: 0)
        metrics["lagSamples"] = lag; metrics["similarity"] = similarity; metrics["noisySimilarity"] = noisySimilarity
        check("Cleaned speech lines up with the original within 1 ms (lip-sync kept)", abs(lag) <= 48, "\(lag) samples")
        check("Cleaned speech is much closer to the clean voice than the noisy input", similarity > 0.9 && similarity > noisySimilarity + 0.15, String(format: "%.3f vs noisy %.3f", similarity, noisySimilarity))
        // Pauses away from speech: the unit opens up to ~0.6 s before a word starts (look-ahead), measured separately.
        let speechOnset = Double(pad) / 48_000, speechOffset = Double(pad + words.count) / 48_000
        // Steady state: the unit suppresses strongly for about a second after speech ends, then settles near 10–13 dB.
        let windows = [(start + 0.05, speechOnset - 0.8), (speechOffset + 1.0, start + length - 0.05)]
        var reductions: [Double] = []
        for (a, b) in windows { reductions.append(db(noisy, Int(a * 48_000), Int(b * 48_000)) - db(out, Int(a * 48_000), Int(b * 48_000))) }
        let lead = db(noisy, Int((speechOnset - 0.6) * 48_000), Int(speechOnset * 48_000)) - db(out, Int((speechOnset - 0.6) * 48_000), Int(speechOnset * 48_000))
        metrics["noiseReductionDB"] = ["pauses": reductions, "lastSecondBeforeSpeech": lead]
        check("Background noise in pauses is clearly reduced (≥ 8 dB in steady state; a bypassed unit gives 0)", reductions.allSatisfy { $0 >= 8 }, reductions.map { String(format: "%.1f dB", $0) }.joined(separator: ", ") + String(format: "; the 0.6 s right before speech: %.1f dB", lead))
        let speechBefore = db(clean, speechStart, speechEnd), speechAfter = db(out, speechStart, speechEnd)
        check("The speech level stays within 3 dB of the clean voice", abs(speechAfter - speechBefore) <= 3, String(format: "clean %.1f, cleaned %.1f dB", speechBefore, speechAfter))
        check("Nothing is written before the range (empty edit)", out.count >= Int(start * 48_000) && db(out, 0, Int(start * 48_000) - 480) < -80)
        var refused = 0
        do { _ = try await VoiceIsolation.process(url: movie, sourceStart: t(start), duration: t(length), destination: cleanedURL) } catch { refused += 1 }
        do { _ = try await VoiceIsolation.process(url: movie, sourceStart: t(0), duration: t(1), destination: root.appendingPathComponent("x.mov"), options: VoiceCleanupOptions(strength: 2)) } catch { refused += 1 }
        check("An existing destination and an invalid strength are refused", refused == 2)
        let eqURL = root.appendingPathComponent("clarity.mov")
        let eqReport = try await VoiceIsolation.process(url: movie, sourceStart: t(start), duration: t(length), destination: eqURL, options: VoiceCleanupOptions(strength: 1, clarity: true))
        check("The clarity EQ variant also stays aligned", eqReport.delayMeasured && abs(eqReport.delaySamples - report.delaySamples) <= 96)
        // The default (70 %) keeps 30 % of the original: still clearly less noise and closer speech, still in sync.
        let defaultURL = root.appendingPathComponent("default.mov")
        let defaultReport = try await VoiceIsolation.process(url: movie, sourceStart: t(start), duration: t(length), destination: defaultURL)
        let defaultOut = try await AIEditingFixtures.pcm(defaultURL)
        let (defaultLag, defaultSimilarity) = bestLag(clean, defaultOut, from: speechStart, to: speechEnd, search: 96)
        var defaultReductions: [Double] = []
        for (a, b) in windows { defaultReductions.append(db(noisy, Int(a * 48_000), Int(b * 48_000)) - db(defaultOut, Int(a * 48_000), Int(b * 48_000))) }
        metrics["default"] = ["strength": VoiceCleanupOptions.defaultStrength, "lag": defaultLag, "similarity": defaultSimilarity, "pauseReductionDB": defaultReductions, "delay": defaultReport.delaySamples]
        check("The default strength (70 %) is in sync, closer to the clean voice and ≥ 5 dB quieter in pauses", VoiceCleanupOptions().strength == 0.7 && abs(defaultLag) <= 48
              && defaultSimilarity > noisySimilarity + 0.1 && defaultReductions.allSatisfy { $0 >= 5 },
              String(format: "lag %d, similarity %.3f vs noisy %.3f, pauses ", defaultLag, defaultSimilarity, noisySimilarity) + defaultReductions.map { String(format: "%.1f dB", $0) }.joined(separator: ", "))

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.generatedMediaRoot = root.appendingPathComponent("Generated")
        var asset = try await MediaImporter.inspect(url: movie); asset.contentHash = try await FileIdentity.sha256(movie)
        var project = Project(name: "음성 정리"); project.sequence.width = 320; project.sequence.height = 180; project.assets = [asset]
        let clip = Clip(name: "대화", assetID: asset.id, start: .zero, sourceStart: t(start), duration: t(length))
        project.sequence.tracks[0].clips = [clip]
        model.history = EditorHistory(project: project)
        model.selectedClipID = clip.id; model.selectedClipIDs = [clip.id]
        check("The editor offers cleanup for footage with sound", model.voiceCleanupProblem == nil, model.voiceCleanupProblem ?? "")
        model.cleanVoice(options: VoiceCleanupOptions())
        model.cancelProductivity()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: model.generatedMediaRoot.path)) ?? []
        check("Cancelling leaves the project unchanged and no file behind", model.project == project && leftovers.isEmpty, "\(leftovers)")
        model.cleanVoice(options: VoiceCleanupOptions())
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let picture = model.project.sequence.tracks[0].clips.first { $0.id == clip.id }
        let child = model.project.sequence.tracks.flatMap(\.clips).first { $0.connection?.parentID == clip.id && $0.title == nil }
        let cleanedInProject = child.flatMap { c in model.project.assets.first { $0.id == c.assetID } }
        check("The footage is muted and a linked audio clip plays the cleaned copy, in one Undo step", picture?.volume == 0 && child != nil && cleanedInProject?.name.contains("음성 정리") == true
              && child?.sourceStart == clip.sourceStart && model.history.memoryUsage.undoCount == 1, model.message + " " + (model.error ?? ""))
        let cleanedFile = cleanedInProject.map { URL(fileURLWithPath: $0.path) }
        check("The cleaned copy is recorded as generated media of this project", cleanedFile.flatMap { GeneratedMediaRegistry.record(for: $0) }.map { $0.purpose == .voiceCleanup && $0.projectID == project.id } == true)
        let output = root.appendingPathComponent("export.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: model.project), to: output) { _ in }
        let exported = try await AIEditingFixtures.pcm(output)
        // Timeline time 0 is source time `start`; compare against the clean voice at the same moment.
        let offset = Int(start * 48_000)
        let shifted = Array(clean[offset...])
        let (exportLag, exportSimilarity) = bestLag(shifted, exported, from: speechStart - offset, to: speechEnd - offset, search: 192)
        metrics["export"] = ["lag": exportLag, "similarity": exportSimilarity]
        check("The exported movie's speech is clean and in sync with the picture timeline (within 2 ms)", abs(exportLag) <= 96 && exportSimilarity > 0.85, "\(exportLag) samples, similarity \(String(format: "%.3f", exportSimilarity))")
        let document = root.appendingPathComponent("Voice.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Save and reopen keep the cleaned sound", try ProjectStore.load(from: document).sequence == model.project.sequence)
        model.undo(); check("One Undo returns to the original sound", model.project == project)
        var title = project; title.sequence.tracks[2].clips = [Clip(name: "제목", start: .zero, duration: t(2), title: Title(text: "제목"))]
        model.history = EditorHistory(project: title); model.selectedClipID = title.sequence.tracks[2].clips[0].id; model.selectedClipIDs = [model.selectedClipID!]
        check("A title is not offered for voice cleanup", model.voiceCleanupProblem != nil)
        var locked = project; locked.sequence.tracks[0].isLocked = true; model.history = EditorHistory(project: locked)
        model.selectedClipID = clip.id; model.selectedClipIDs = [clip.id]
        check("A locked track is refused", model.voiceCleanupProblem != nil)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("VOICE_CLEANUP_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
