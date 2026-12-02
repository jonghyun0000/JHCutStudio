import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U8 beat detection: tempo and beat times on drum patterns (octave choice reported), forced tempo, source ranges,
/// the two bundled library tracks whose tempo is known from their generator, beat markers and the editor flow.
@main struct BeatDetectionProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    /// Kick on 1 & 3, snare on 2 & 4, hats on eighths, a bass drone. Returns the beat times.
    static func writeDrums(_ url: URL, bpm: Double, seconds: Double, first: Double) throws -> [Double] {
        let rate = 44_100.0, n = Int(seconds * rate)
        var x = [Float](repeating: 0, count: n)
        func add(_ at: Double, _ length: Double, _ f: (Double) -> Double) { let s = Int(at * rate); for i in 0..<Int(length * rate) where s + i >= 0 && s + i < n { x[s + i] += Float(f(Double(i) / rate)) } }
        var beats: [Double] = [], k = 0, time = first
        let period = 60 / bpm
        while time < seconds - 0.2 {
            beats.append(time)
            if k % 2 == 0 { add(time, 0.15) { 0.9 * exp(-$0 * 25) * sin(2 * .pi * (55 + 90 * exp(-$0 * 40)) * $0) } }
            else { add(time, 0.12) { Double.random(in: -1...1) * 0.45 * exp(-$0 * 35) + 0.3 * exp(-$0 * 30) * sin(2 * .pi * 190 * $0) } }
            for eighth in [0.0, 0.5] { add(time + eighth * period, 0.03) { Double.random(in: -1...1) * 0.12 * exp(-$0 * 90) } }
            time += period; k += 1
        }
        for i in 0..<n { x[i] += Float(0.05 * sin(2 * .pi * 110 * Double(i) / rate)) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!; buffer.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { buffer.floatChannelData![0][i] = max(-1, min(1, x[i])) }
        try file.write(from: buffer)
        return beats
    }

    /// Share of true beats with a detected beat within 20 ms, and the tempo octave relation (1, 2 or 0.5; 0 = none).
    static func score(_ analysis: BeatAnalysis, truth: [Double], bpm: Double) -> (hit: Double, octave: Double) {
        let inner = truth.filter { $0 > (truth.first ?? 0) + 0.01 && $0 < (truth.last ?? 0) - 0.01 }
        let hits = inner.filter { b in analysis.beats.contains { abs($0 - b) <= 0.02 } }.count
        let ratio = analysis.tempo / bpm
        let octave = [1.0, 2.0, 0.5].first { abs(ratio - $0) / $0 < 0.02 } ?? 0
        // At half tempo only every other true beat can be hit.
        let expected = octave == 0.5 ? 0.5 : 1.0
        return (Double(hits) / Double(max(1, inner.count)) / expected, octave)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/BeatDetectionProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var octaves: [String: Double] = [:]
        for bpm in [90.0, 120.0, 128.0, 150.0] {
            let url = root.appendingPathComponent("drums-\(Int(bpm)).wav")
            let truth = try writeDrums(url, bpm: bpm, seconds: 30, first: 0.5)
            let analysis = try await BeatDetector.analyze(url: url, sourceStart: .zero, duration: t(30))
            let (hit, octave) = score(analysis, truth: truth, bpm: bpm)
            octaves["\(Int(bpm))"] = analysis.tempo
            check("\(Int(bpm)) BPM drums: exact tempo and ≥ 95 % of beats within 20 ms", octave == 1 && hit >= 0.95, String(format: "%.2f BPM, %.0f%% of beats", analysis.tempo, hit * 100))
        }
        for bpm in [72.0, 175.0] {
            let url = root.appendingPathComponent("drums-\(Int(bpm)).wav")
            let truth = try writeDrums(url, bpm: bpm, seconds: 30, first: 0.5)
            let analysis = try await BeatDetector.analyze(url: url, sourceStart: .zero, duration: t(30))
            let (hit, octave) = score(analysis, truth: truth, bpm: bpm)
            octaves["\(Int(bpm))"] = analysis.tempo
            check("\(Int(bpm)) BPM drums: tempo is the true one or its octave, and its grid sits on the true beats", octave != 0 && hit >= 0.9, String(format: "%.2f BPM (×%.1f), %.0f%%", analysis.tempo, octave, hit * 100))
            let forced = try await BeatDetector.analyze(url: url, sourceStart: .zero, duration: t(30), tempo: bpm)
            let (forcedHit, forcedOctave) = score(forced, truth: truth, bpm: bpm)
            check("\(Int(bpm)) BPM drums: choosing the other octave (×2 / ÷2) gives the true grid", forcedOctave == 1 && forcedHit >= 0.9, String(format: "%.2f BPM, %.0f%%", forced.tempo, forcedHit * 100))
        }
        metrics["tempos"] = octaves
        let drums = root.appendingPathComponent("drums-120.wav")
        let part = try await BeatDetector.analyze(url: drums, sourceStart: t(10), duration: t(10))
        check("A source range reports absolute beat times inside it", part.beats.allSatisfy { $0 >= 10 && $0 <= 20 } && part.beats.contains { abs($0 - 12.5) <= 0.02 }, part.beats.prefix(3).map { String(format: "%.3f", $0) }.joined(separator: " "))
        var refused = 0
        do { _ = try await BeatDetector.analyze(url: drums, sourceStart: .zero, duration: t(2)) } catch { refused += 1 }
        do { _ = try await BeatDetector.analyze(url: drums, sourceStart: .zero, duration: t(BeatDetector.maximumSeconds + 1)) } catch { refused += 1 }
        check("Too-short and over-long ranges are refused", refused == 2)

        // ---- Bundled library music with known tempo (from Scripts/generate-assets.py: kicks on every quarter from 0 s) ----
        let library = URL(fileURLWithPath: "Resources/Library")
        for (file, bpm, length) in [("Audio/Original/soft-pulse.wav", 96.0, 30.0), ("Audio/Original/morning-plucks.wav", 120.0, 32.0)] {
            let url = library.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: url.path) else { check("Bundled \(file) is present", false); continue }
            let truth = stride(from: 0.0, to: length, by: 60 / bpm).map { $0 }
            let analysis = try await BeatDetector.analyze(url: url, sourceStart: .zero, duration: t(length))
            let (hit, octave) = score(analysis, truth: truth, bpm: bpm)
            metrics["library.\(Int(bpm))"] = ["tempo": analysis.tempo, "hit": hit, "confidence": analysis.confidence]
            check("Bundled music \(file): tempo \(Int(bpm)) BPM (or its octave) and beats on the known grid", octave != 0 && hit >= 0.9, String(format: "%.2f BPM (×%.1f), %.0f%%", analysis.tempo, octave, hit * 100))
        }

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        let asset = try await MediaImporter.inspect(url: drums)
        var project = Project(name: "박자"); project.assets = [asset]
        let music = Clip(name: "드럼", assetID: asset.id, start: t(1), sourceStart: t(0.5), duration: t(20))
        project.sequence.tracks[3].clips = [music]
        model.history = EditorHistory(project: project)
        model.selectedClipID = music.id; model.selectedClipIDs = [music.id]
        model.analyzeBeats()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Editor beat analysis covers the clip and changes nothing", model.beatAnalysisCoversSelection && model.project == project, model.message)
        let every = model.beatTimes(every: 1), bars = model.beatTimes(every: 4)
        // Source beat 0.5 s is at timeline 1 s; beats every 0.5 s → frames at 30 fps are exact.
        check("Beat times map onto the timeline frame grid inside the clip", every.first == t(1) && every.count >= 39 && zip(every, every.dropFirst()).allSatisfy { ($1 - $0) == t(0.5) },
              "\(every.count) beats; first \(every.prefix(3).map { String(format: "%.4f", $0.seconds) }); spacings \(Set(zip(every, every.dropFirst()).map { String(format: "%.4f", ($1 - $0).seconds) }).sorted())")
        check("Every fourth beat is a bar", bars.count == (every.count + 3) / 4 && bars.first == t(1))
        check("Adding bar markers is one edit with numbered names", model.addBeatMarkers(every: 4) && model.project.sequence.markers?.count == bars.count && model.project.sequence.markers?.first?.name == "마디 1" && model.history.memoryUsage.undoCount == 1)
        check("Adding beat markers skips the bars already marked", model.addBeatMarkers(every: 1) && model.project.sequence.markers?.count == every.count)
        let document = root.appendingPathComponent("Beats.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Markers survive save and reopen", try ProjectStore.load(from: document).sequence.markers == model.project.sequence.markers)
        model.undo(); model.undo(); check("Undo removes them", model.project == project)
        model.analyzeBeats(tempo: 60)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Choosing half tempo gives every other beat", model.beatTimes(every: 1).count < every.count / 2 + 2 && abs((model.beatAnalysis?.analysis.tempo ?? 0) - 60) < 0.01)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("BEAT_DETECTION_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
