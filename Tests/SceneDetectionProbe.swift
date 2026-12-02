import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U2 scene detection: frame-exact hard cuts, a fade through black, flash and dip rejection, no false cuts in
/// continuous footage, option checks, cancellation, and the editor flow (split, markers, Undo, save).
@main struct SceneDetectionProbe {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/SceneDetectionProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rows: [[String: Any]] = [], metrics: [String: Any] = [:]
        func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
        defer {
            try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
            try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        }
        func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }
        func describe(_ cuts: [SceneCut]) -> String { cuts.map { String(format: "%.3f%@", $0.sourceTime.seconds, $0.kind == .cut ? "" : "g") }.joined(separator: " ") }

        // ---- Synthetic: four hard cuts, a fade through black into a new shot, a flash and a dip inside a shot ----
        let movie = root.appendingPathComponent("scenes.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: 20, scenes: [3.0, 6.5, 10.0, 13.2, 17.0], flashes: [8.0], fades: [(14.5, 15.3), (16.5, 17.5)])
        let movieHash = try await FileIdentity.sha256(movie)
        let result = try await SceneDetector.analyze(url: movie, sourceStart: .zero, duration: t(20))
        metrics["synthetic.cuts"] = result.cuts.map { ["t": $0.sourceTime.seconds, "kind": $0.kind.rawValue, "score": $0.score] }
        metrics["synthetic.elapsed"] = result.elapsedSeconds
        let hard = result.cuts.filter { $0.kind == .cut }.map(\.sourceTime)
        check("Every hard cut is found on its exact first frame", hard == [t(3.0), t(6.5), t(10.0), t(13.2)], describe(result.cuts))
        let gradual = result.cuts.filter { $0.kind == .gradual }
        check("The fade through black into a new shot is found within one frame after the black", gradual.count == 1 && abs(gradual[0].sourceTime.seconds - 17.0) <= 1.0 / 30 + 1e-9, describe(gradual))
        check("A one-frame flash is not a scene change", !result.cuts.contains { abs($0.sourceTime.seconds - 8.0) < 0.2 })
        check("A dip to black that returns to the same shot is not a scene change", !result.cuts.contains { $0.sourceTime.seconds > 14.3 && $0.sourceTime.seconds < 15.6 })
        check("All 600 frames were read", result.frameCount == 600, "\(result.frameCount)")
        check("Scores are in 0…1 and hard cuts score above the mid threshold", result.cuts.allSatisfy { (0...1).contains($0.score) } && result.cuts.filter { $0.kind == .cut }.allSatisfy { $0.score >= 0.26 })
        // Range: only part of the file, times stay absolute source times.
        let part = try await SceneDetector.analyze(url: movie, sourceStart: t(5), duration: t(7))
        check("A partial range reports absolute source times inside it", part.cuts.map(\.sourceTime) == [t(6.5), t(10.0)], describe(part.cuts))
        // Continuous footage with motion and a brightness ramp: nothing at the highest sensitivity.
        let plain = root.appendingPathComponent("plain.mov")
        try await AIEditingFixtures.makeCodedMovie(plain, seconds: 12, scenes: [0.0])
        let calm = try await SceneDetector.analyze(url: plain, sourceStart: .zero, duration: t(12), options: SceneDetectionOptions(sensitivity: 1))
        check("Continuous moving footage gives no scene change even at full sensitivity", calm.cuts.isEmpty, describe(calm.cuts))
        let low = try await SceneDetector.analyze(url: movie, sourceStart: .zero, duration: t(20), options: SceneDetectionOptions(sensitivity: 0))
        check("Lowest sensitivity keeps only the strong changes", low.cuts.count < result.cuts.count && Set(low.cuts.map(\.sourceTime)).isSubset(of: Set(result.cuts.map(\.sourceTime))), describe(low.cuts))
        let spaced = try await SceneDetector.analyze(url: movie, sourceStart: .zero, duration: t(20), options: SceneDetectionOptions(minimumShotSeconds: 4))
        check("Minimum shot length thins out close changes, keeping the stronger", zip(spaced.cuts, spaced.cuts.dropFirst()).allSatisfy { $1.sourceTime.seconds - $0.sourceTime.seconds >= 4 } && spaced.cuts.count < result.cuts.count, describe(spaced.cuts))
        // Refusals.
        var refusals = 0
        for options in [SceneDetectionOptions(sensitivity: 1.5), SceneDetectionOptions(minimumShotSeconds: 0)] {
            do { _ = try await SceneDetector.analyze(url: movie, sourceStart: .zero, duration: t(20), options: options) } catch { refusals += 1 }
        }
        do { _ = try await SceneDetector.analyze(url: movie, sourceStart: .zero, duration: t(SceneDetector.maximumSeconds + 1)) } catch { refusals += 1 }
        let audioOnly = root.appendingPathComponent("tone.wav"); try AIEditingFixtures.writeTone(audioOnly, seconds: 2, silence: [])
        do { _ = try await SceneDetector.analyze(url: audioOnly, sourceStart: .zero, duration: t(2)) } catch { refusals += 1 }
        check("Invalid sensitivity, zero shot length, over-long ranges and audio-only files are refused", refusals == 4, "\(refusals)/4")
        let long = root.appendingPathComponent("long.mov")
        try await AIEditingFixtures.makeCodedMovie(long, seconds: 40, scenes: [10, 20, 30])
        let task = Task { try await SceneDetector.analyze(url: long, sourceStart: .zero, duration: t(40)) }
        try await Task.sleep(nanoseconds: 30_000_000); task.cancel()
        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true } catch { cancelled = false }
        check("Analysis stops when cancelled", cancelled)

        // ---- Mapping onto clips ----
        let asset = try await MediaImporter.inspect(url: movie)
        let record = SceneAnalysisRecord(result: result, assetID: asset.id, projectID: UUID())
        let clip = Clip(name: "A", assetID: asset.id, start: t(2), sourceStart: t(1), duration: t(18))
        let points = SceneEditing.points(record, clip: clip, frameRate: FrameRate())
        check("Source changes map to timeline frames inside the clip", points.map(\.timelineTime) == [t(4.0), t(7.5), t(11.0), t(14.2), t(18.0 + 1.0 / 30)].map { (try? TimelineCutting.frameBoundary($0, rate: FrameRate(), up: true)) ?? $0 },
              points.map { String(format: "%.3f", $0.timelineTime.seconds) }.joined(separator: " "))
        var fast = clip; fast.playbackRate = PlaybackRate(numerator: 2, denominator: 1); fast.duration = t(9)
        check("At 2× speed the points land at half the distance", SceneEditing.points(record, clip: fast, frameRate: FrameRate()).first?.timelineTime == t(3.0))
        var trimmed = clip; trimmed.sourceStart = t(7); trimmed.duration = t(5)
        check("A trimmed clip only offers the changes inside its source range", SceneEditing.points(record, clip: trimmed, frameRate: FrameRate()).map(\.sourceTime) == [t(10.0)])
        var other = clip; other.assetID = UUID()
        check("A different media file gets no points", SceneEditing.points(record, clip: other, frameRate: FrameRate()).isEmpty)

        // ---- Editor flow ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        var project = Project(name: "장면"); project.sequence.width = 640; project.sequence.height = 360; project.assets = [asset]
        let main = Clip(name: "영상", assetID: asset.id, duration: t(20))
        project.sequence.tracks[0].clips = [main]
        model.history = EditorHistory(project: project)
        model.selectedClipID = main.id; model.selectedClipIDs = [main.id]
        model.analyzeScenes()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Editor analysis finds the same five changes and selects them", model.sceneSplitPoints.count == 5 && model.selectedSceneCutIDs.count == 5 && model.project == project, model.message)
        model.selectedSceneCutIDs.remove(model.sceneSplitPoints[4].id)
        check("Splitting at four checked changes is one edit", model.splitAtSelectedScenes() && model.history.memoryUsage.undoCount == 1, model.message)
        let pieces = model.project.sequence.tracks[0].clips.sorted { $0.start < $1.start }
        check("The clip became five contiguous pieces with the original source times", pieces.map(\.start) == [.zero, t(3), t(6.5), t(10), t(13.2)] && pieces.map(\.sourceStart) == [.zero, t(3), t(6.5), t(10), t(13.2)] && pieces.last?.end == t(20))
        check("The first piece keeps the clip's identity", pieces.first?.id == main.id)
        model.selectedClipID = pieces.last!.id; model.selectedClipIDs = [pieces.last!.id]
        check("The same analysis still offers the remaining change in the last piece", model.sceneSplitPoints.map(\.sourceTime) == [result.cuts.last!.sourceTime])
        model.undo(); check("Undo restores the single clip", model.project == project)
        model.selectedClipID = main.id; model.selectedClipIDs = [main.id]; model.selectedSceneCutIDs = Set(model.sceneSplitPoints.map(\.id))
        check("Adding markers adds five scene markers in one edit", model.addSceneMarkers() && model.project.sequence.markers?.count == 5 && model.project.sequence.markers?.first?.name == "장면 1", model.message)
        check("Adding them again adds nothing", model.addSceneMarkers() && model.project.sequence.markers?.count == 5)
        let document = root.appendingPathComponent("Scenes.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Markers survive save and reopen", try ProjectStore.load(from: document).sequence.markers == model.project.sequence.markers)
        model.undo(); check("Undo removes the markers", model.project == project)
        var locked = project; locked.sequence.tracks[0].isLocked = true; model.history = EditorHistory(project: locked)
        model.selectedSceneCutIDs = Set(model.sceneSplitPoints.map(\.id))
        check("A locked track refuses splitting", !model.splitAtSelectedScenes() && model.project == locked && model.error != nil); model.error = nil
        var foreign = project; foreign.id = UUID(); model.history = EditorHistory(project: foreign)
        check("An analysis from another project is not offered", model.sceneSplitPoints.isEmpty)
        let movieHashAfter = try await FileIdentity.sha256(movie)
        check("Analysed source file is byte-identical", movieHashAfter == movieHash)

        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("SCENE_DETECTION_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
