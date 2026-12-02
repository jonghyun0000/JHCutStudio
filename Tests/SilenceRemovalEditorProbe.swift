import Foundation
import AppKit
import AVFoundation
import CoreImage
import ImageIO
import JHCutCore

@MainActor private final class SilenceProbeGate {
    var reached = false
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { reached = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
    func awaitReached() async throws {
        for _ in 0..<2000 { if reached { return }; try await Task.sleep(nanoseconds: 5_000_000) }
        throw ProjectError("Silence apply barrier was not reached")
    }
}

/// Exercises production EditorModel commands. Optional private media manifest is local-only;
/// automatic checks establish signal/time preservation, never human speech accuracy.
@main struct SilenceRemovalEditorProbe {
    struct RealCase: Decodable { let path: String; let start: Double; let duration: Double; let sha256: String }
    @MainActor static func settle(_ model: EditorModel) async throws {
        for _ in 0..<18000 {
            if !model.isBuilding && !model.isLiveRendering && !model.productivityBusy { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ProjectError("Editor rendering did not settle")
    }
    static func wav(_ url: URL, amplitude: Float = 0.3) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 384000)!; buffer.frameLength = 384000
        for i in 0..<384000 {
            buffer.floatChannelData![0][i] = (96000..<240000).contains(i) ? 0 : amplitude * Float(sin(Double(i) * 2 * .pi * 440 / 48000))
        }
        try file.write(from: buffer)
    }
    static func png(_ url: URL) throws {
        let image = CIImage(color: CIColor(red: 0.2, green: 0.45, blue: 0.8)).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 180))
        let cg = CIContext().createCGImage(image, from: image.extent)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw ProjectError("Fixture image write failed") }
    }
    static func captionPair(parent: Clip, hidden: Bool = false) -> [Track] {
        let group = UUID()
        var original = Clip(name: "Manual timing fixture", start: parent.start, duration: parent.duration,
                            title: Title(text: "검증용 원문", fontSize: 20, x: 0.5, y: 0.65))
        original.captionRole = .original; original.captionGroupID = group; original.captionHidden = hidden
        original.captionMetadata = CaptionMetadata(language: "ko", originalLanguage: "ko", originalText: "검증용 원문", generatedText: "검증용 원문")
        original.connection = ClipConnection(parentID: parent.id, sourceStart: parent.sourceStart, sourceDuration: parent.sourceDuration, generatedText: "검증용 원문")
        var translated = original; translated.id = UUID(); translated.captionRole = .translation
        translated.title?.text = "Manual timing fixture"; translated.title?.y = 0.8
        translated.captionMetadata?.language = "en"; translated.captionMetadata?.translatedFrom = original.id
        return [Track(name: "Original timing fixture", kind: .title, clips: [original]), Track(name: "Translation timing fixture", kind: .title, clips: [translated])]
    }
    static func linkedCaptionsValid(_ project: Project) -> Bool {
        let clips = project.sequence.tracks.flatMap(\.clips)
        for c in clips where c.captionRole == .original || c.captionRole == .translation {
            guard let connection = c.connection, let p = clips.first(where: { $0.id == connection.parentID }),
                  c.start >= p.start, c.end <= p.end, connection.sourceStart >= p.sourceStart,
                  connection.sourceStart + connection.sourceDuration <= p.sourceStart + p.sourceDuration else { return false }
            if c.captionRole == .translation {
                guard let id = c.captionMetadata?.translatedFrom, let original = clips.first(where: { $0.id == id }),
                      original.captionRole == .original, original.start == c.start, original.duration == c.duration else { return false }
            }
        }
        return !clips.filter { $0.captionRole == .original }.isEmpty && !clips.filter { $0.captionRole == .translation }.isEmpty
    }
    @MainActor static func model(_ project: Project, at root: URL) -> EditorModel {
        let m = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")),
                            exportHistoryURL: root.appendingPathComponent("journal.json"), proxyCache: ProxyCache(directory: root.appendingPathComponent("Proxy")))
        m.generatedMediaRoot = root.appendingPathComponent("Generated"); m.backupRoot = root.appendingPathComponent("Backups")
        m.history = EditorHistory(project: project)
        return m
    }
    @MainActor static func clean(_ m: EditorModel) {
        m.asyncJobBarrier = nil; m.pausePlayback(); m.cancelProductivity()
    }
    static func decodeVideo(_ url: URL, expectedFrames: Int64, frameRate: FrameRate) async throws -> [String: Any] {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ProjectError("Output video track missing") }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false; reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ProjectError("Video decode start failed") }
        var count: Int64 = 0, timesMatch = true
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(sample) != nil {
                timesMatch = timesMatch && CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), frameRate.time(forFrame: count).cmTime) == 0
                count += 1
            }
        }
        return ["frames": count, "expectedFrames": expectedFrames, "monotonicExactFrameTimes": timesMatch,
                "completed": reader.status == .completed, "passed": count == expectedFrames && timesMatch && reader.status == .completed]
    }
    /// Independent decoded mono signal in the requested absolute time range, 48kHz.
    static func decodeAudio(_ url: URL, start: Double, duration: Double) async throws -> [Float] {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ProjectError("Audio track missing") }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000), duration: CMTime(seconds: duration, preferredTimescale: 48000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        reader.add(output); guard reader.startReading() else { throw reader.error ?? ProjectError("Audio decode start failed") }
        var values: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            try autoreleasepool {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { throw ProjectError("Missing decoded audio data") }
                let length = CMBlockBufferGetDataLength(block), pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                var chunk = [Float](repeating: 0, count: length / 4)
                let status = chunk.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                guard status == 0, pts.isFinite, chunk.allSatisfy(\.isFinite) else { throw ProjectError("Invalid decoded audio") }
                let lo = max(0, min(chunk.count, Int(ceil((start - pts) * 48000 - 0.0001))))
                let hi = max(lo, min(chunk.count, Int(ceil((start + duration - pts) * 48000 - 0.0001))))
                values.append(contentsOf: chunk[lo..<hi])
            }
        }
        guard reader.status == .completed else { throw reader.error ?? ProjectError("Audio decode incomplete") }
        return values
    }
    static func pixels(_ image: CGImage) -> [UInt8] {
        let w = 54, h = 96; var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let c = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .high; c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)); return bytes
    }
    static func frameDifference(source: URL, sourceTime: Double, output: URL, outputTime: Double) throws -> Double {
        func frame(_ url: URL, _ time: Double) throws -> CGImage {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url)); gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            return try gen.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600000), actualTime: nil)
        }
        let a = pixels(try frame(source, sourceTime)), b = pixels(try frame(output, outputTime))
        return a.indices.filter { $0 % 4 != 3 }.reduce(0.0) { $0 + abs(Double(a[$1]) - Double(b[$1])) } / Double(54 * 96 * 3)
    }
    static func correlation(_ source: [Float], _ output: [Float], sourceOffset: Int, outputOffset: Int, count: Int) -> Double? {
        guard sourceOffset >= 0, outputOffset >= 0, sourceOffset + count <= source.count, outputOffset + count <= output.count else { return nil }
        var xy = 0.0, xx = 0.0, yy = 0.0
        for i in 0..<count { let x = Double(source[sourceOffset+i]), y = Double(output[outputOffset+i]); xy += x*y; xx += x*x; yy += y*y }
        guard xx > 1e-10 && yy > 1e-10 else { return nil }
        return xy / sqrt(xx * yy)
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/SilenceRemovalEditor")
        var checks: [[String: Any]] = [], reports: [[String: Any]] = []
        func saveReport(completed: Bool = false) {
            try? JSONSerialization.data(withJSONObject: ["completed": completed, "checks": checks, "media": reports], options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"), options: .atomic)
        }
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            checks.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)")
            saveReport()
        }
        saveReport()
        if let manifest = ProcessInfo.processInfo.environment["JHCUT_SILENCE_REAL_MANIFEST"] {
            let cases = try JSONDecoder().decode([RealCase].self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
            guard cases.count == 3 else { throw ProjectError("Exactly three approved real-media cases required") }
            for (index, item) in cases.enumerated() {
                let name = "Real clip \(index+1)", folder = root.appendingPathComponent("case-\(index+1)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let source = URL(fileURLWithPath: item.path), beforeHash = try await FileIdentity.sha256(source)
                guard beforeHash == item.sha256 else { throw ProjectError("Real-media identity mismatch") }
                var asset = try await MediaImporter.inspect(url: source); asset.contentHash = beforeHash
                var p = Project(name: name); p.sequence.width = 540; p.sequence.height = 960
                p.assets = [asset]
                let clip = Clip(name: "Approved local iPhone range", assetID: asset.id, sourceStart: MediaTime(seconds: item.start), duration: MediaTime(seconds: item.duration))
                p.sequence.tracks[0].clips = [clip]; p.sequence.tracks += captionPair(parent: clip, hidden: true)
                try ProjectValidator.validate(p)
                try ProjectStore.save(p, to: folder.appendingPathComponent("original.jhcut"))
                let m = model(p, at: folder); defer { clean(m) }
                m.selectedClipID = clip.id; m.selectedClipIDs = [clip.id]
                m.analyzeSilences(); await m.productivityTask?.value
                guard let analysis = m.audioResult, let plan = m.silenceRemovalPlan else { throw ProjectError("Real analysis/plan missing: \(m.error ?? "unknown")") }
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(analysis).write(to: folder.appendingPathComponent("audio-analysis.json"))
                check(name + " analysis has no project side effects", m.project == p && m.selectedSilenceCutIDs.isEmpty && !m.history.canUndo)
                check(name + " conservative production defaults", analysis.options.silenceThresholdDBFS == -50 && analysis.options.minimumSilenceDuration == 0.6)
                check(name + " cuts remain within measured silence and padding", plan.cuts.allSatisfy { cut in analysis.silenceRegions.contains { cut.sourceStart >= $0.start + MediaTime(seconds: m.silencePadding) && cut.sourceEnd <= $0.start + $0.duration - MediaTime(seconds: m.silencePadding) } })
                m.selectAllSilenceCuts(); m.applySilenceRemoval(); await m.productivityTask?.value; try await settle(m)
                let edited = m.project
                check(name + " duration matches planned removal", abs(edited.sequence.duration.seconds - (item.duration - plan.removedDuration.seconds)) < 0.00001)
                check(name + " original and translation retain matching parents/times", linkedCaptionsValid(edited))
                if plan.cuts.isEmpty {
                    check(name + " zero candidates preserves document and history", edited == p && !m.history.canUndo)
                } else {
                    check(name + " selected cuts make exactly one history entry", m.history.memoryUsage.undoCount == 1)
                    m.undo(); try await settle(m); check(name + " one Undo restores exact input project", m.project == p && !m.history.canUndo)
                    m.redo(); try await settle(m); check(name + " one Redo restores exact edited project", m.project == edited)
                }
                let doc = folder.appendingPathComponent("edited.jhcut"); m.save(to: doc)
                let reopened = try ProjectStore.load(from: doc)
                check(name + " saved/reopened sequence equals edited sequence", reopened.sequence == edited.sequence && !m.dirty)
                let render = try await TimelineRenderer.build(project: reopened, documentURL: doc)
                let movie = folder.appendingPathComponent("edited.mp4"); try await ExportJob(videoBitRate: 4_000_000).export(plan: render, to: movie) { _ in }
                let expectedFrames = Int64((edited.sequence.duration.seconds * edited.sequence.frameRate.fps).rounded())
                let decoded = try await decodeVideo(movie, expectedFrames: expectedFrames, frameRate: edited.sequence.frameRate)
                check(name + " every exported video frame decodes with exact time", decoded["passed"] as? Bool == true)
                let sourcePCM = try await decodeAudio(source, start: item.start, duration: item.duration)
                let outputPCM = try await decodeAudio(movie, start: 0, duration: edited.sequence.duration.seconds)
                check(name + " whole exported audio decodes to expected sample count", abs(outputPCM.count - Int((edited.sequence.duration.seconds * 48000).rounded())) <= 1, "\(outputPCM.count) mono48k samples")
                let kept = edited.sequence.tracks[0].clips.sorted { $0.start < $1.start }
                var comparisons: [[String: Any]] = []
                for segment in kept {
                    let frame = Int64(((segment.start.seconds + segment.duration.seconds / 2) * 30).rounded(.down))
                    let t = Double(frame) / 30, sourceT = segment.sourceStart.seconds + t - segment.start.seconds
                    let difference = try frameDifference(source: source, sourceTime: sourceT, output: movie, outputTime: t)
                    check(name + " retained segment frame matches source", difference < 12, String(format: "mean RGB difference %.3f", difference))
                    // Compare the whole retained signal, except 100ms at each AAC cut boundary.
                    let relative = min(0.1, segment.duration.seconds / 4)
                    let count = max(1, Int((segment.duration.seconds - 2 * relative) * 48000))
                    let sourceOffset = Int(((segment.sourceStart.seconds - item.start + relative) * 48000).rounded())
                    let outputOffset = Int(((segment.start.seconds + relative) * 48000).rounded())
                    check(name + " retained audio comparison covers complete interior", sourceOffset >= 0 && outputOffset >= 0 && sourceOffset + count <= sourcePCM.count && outputOffset + count <= outputPCM.count)
                    let corr = correlation(sourcePCM, outputPCM, sourceOffset: sourceOffset, outputOffset: outputOffset, count: count)
                    if let corr { check(name + " retained audio signal correlates after AAC", corr > 0.97, String(format: "correlation %.6f", corr)) }
                    comparisons.append(["sourceStart": segment.sourceStart.seconds, "timelineStart": segment.start.seconds, "duration": segment.duration.seconds, "frameRGBMeanError": difference, "audioCorrelation": corr.map { $0 as Any } ?? NSNull(), "audioComparedSamples": corr == nil ? 0 : count, "audioBoundaryExcludedSecondsEach": relative])
                }
                let afterHash = try await FileIdentity.sha256(source)
                check(name + " real source copy remains byte-identical", beforeHash == afterHash)
                reports.append(["case": index+1, "sourceStart": item.start, "inputDuration": item.duration, "sourceSHA256": beforeHash, "sourceUnchanged": beforeHash == afterHash,
                                "detectedSilenceRegions": analysis.silenceRegions.count, "removedCutCount": plan.cuts.count, "removedSeconds": plan.removedDuration.seconds, "outputDuration": edited.sequence.duration.seconds,
                                "decode": decoded, "segments": comparisons, "output": movie.path, "semanticSpeechAccuracy": "not measured; no human reference", "captionFixture": "manual timing-only, hidden in output; not recognition or translation evidence"])
                saveReport()
            }
        } else {
            let sound = root.appendingPathComponent("source.wav"), picture = root.appendingPathComponent("source.png")
            try wav(sound); try png(picture)
            let audio = try await MediaImporter.inspect(url: sound), image = try await MediaImporter.inspect(url: picture)
            var p = Project(name: "Silence removal editor fixture"); p.sequence.width = 320; p.sequence.height = 180; p.assets = [audio, image]
            let clip = Clip(name: "Known tone and silence", assetID: audio.id, duration: MediaTime(seconds: 8))
            p.sequence.tracks[0].clips = [Clip(assetID: image.id, duration: clip.duration)]
            p.sequence.tracks[3].clips = [clip]; p.sequence.tracks += captionPair(parent: clip)
            try ProjectValidator.validate(p)
            func ready(_ label: String) async throws -> EditorModel {
                let folder = root.appendingPathComponent(label); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let m = model(p, at: folder); m.selectedClipID = clip.id; m.selectedClipIDs = [clip.id]
                m.analyzeSilences(); await m.productivityTask?.value
                guard m.audioResult != nil, m.silenceRemovalPlan?.cuts.isEmpty == false else { throw ProjectError("Generated silence analysis missing \(m.error ?? "")") }
                return m
            }
            do {
                let m = try await ready("apply"); defer { clean(m) }
                check("Analysis is read-only with no cut preselected", m.project == p && m.selectedSilenceCutIDs.isEmpty && !m.history.canUndo)
                let plan = m.silenceRemovalPlan!
                check("Detected deletion is contained inside known digital silence", plan.cuts.allSatisfy { $0.sourceStart >= MediaTime(seconds: 2.15) && $0.sourceEnd <= MediaTime(seconds: 4.85) })
                m.applySilenceRemoval(); await m.productivityTask?.value
                check("Apply without selection changes nothing", m.project == p && !m.history.canUndo)
                m.selectAllSilenceCuts(); check("Selecting candidates is read-only", m.project == p && m.selectedSilenceCutIDs.count == plan.cuts.count)
                m.applySilenceRemoval(); await m.productivityTask?.value; try await settle(m)
                let edited = m.project
                check("Selected candidates apply in one Undo transaction", m.history.memoryUsage.undoCount == 1 && edited != p)
                check("All tracks retain synchronization and caption links", linkedCaptionsValid(edited) && edited.sequence.tracks[0].clips.count == edited.sequence.tracks[3].clips.count)
                m.undo(); try await settle(m); check("Undo restores exact project", m.project == p && !m.history.canUndo)
                m.redo(); try await settle(m); check("Redo restores exact edited project", m.project == edited)
                let doc = root.appendingPathComponent("edited.jhcut"); m.save(to: doc)
                check("Saved edited sequence reopens", try ProjectStore.load(from: doc).sequence == edited.sequence && !m.dirty)
            }
            for change in ["cancel", "document", "ABA", "selection", "selectedCuts", "padding", "threshold", "source"] {
                let m = try await ready("barrier-" + change); defer { clean(m) }
                m.selectAllSilenceCuts(); let gate = SilenceProbeGate()
                m.asyncJobBarrier = { if $0 == "silenceRemoval.beforeApply" { await gate.wait() } }
                m.applySilenceRemoval(); let task = m.productivityTask
                try await gate.awaitReached()
                switch change {
                case "cancel": m.cancelProductivity()
                case "document": _ = m.perform(.rename("Changed during apply"))
                case "ABA": _ = m.perform(.rename("Temporary")); m.undo()
                case "selection": m.selectedClipID = nil; m.selectedClipIDs = []
                case "selectedCuts": m.selectedSilenceCutIDs = []
                case "padding": m.silencePadding += 0.1
                case "threshold": m.silenceThresholdDBFS += 1
                case "source": try wav(sound, amplitude: 0.2)
                default: break
                }
                let expected = m.project, count = m.history.memoryUsage.undoCount
                gate.release(); await task?.value
                check("Apply rejects intervening " + change, m.project == expected && m.history.memoryUsage.undoCount == count && !m.productivityBusy && m.productivityTask == nil)
                if change == "source" { try wav(sound) }
            }
            do {
                let m = try await ready("busy"); defer { clean(m) }; m.selectAllSilenceCuts(); m.isExporting = true
                m.applySilenceRemoval(); await m.productivityTask?.value
                check("Exporting blocks silence application", m.project == p && !m.history.canUndo); m.isExporting = false
            }
        }
        let failures = checks.filter { $0["passed"] as? Bool == false }.count
        saveReport(completed: true)
        print("SILENCE_REMOVAL_EDITOR_RESULT checks=\(checks.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
