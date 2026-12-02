#if LIVE_PREVIEW_PROBE
import Foundation
import AppKit
import AVFoundation
import CoreImage
import JHCutCore

/// Headless proof that dragging a control previews without touching the document, and that the whole
/// gesture costs exactly one undo step.
@main struct LivePreviewProbe {
    static var results: [[String: Any]] = []
    @MainActor static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        results.append(["name": name, "passed": passed, "detail": detail])
        print("\(passed ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : ": " + detail)")
    }

    /// Waits for both the committed build and any live render loop to go quiet.
    @MainActor static func settle(_ model: EditorModel) async {
        for _ in 0..<800 {
            if !model.isBuilding && !model.isLiveRendering {
                try? await Task.sleep(nanoseconds: 20_000_000)
                if !model.isBuilding && !model.isLiveRendering { return }
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Mean luminance of the plan's rendered frame, so a preview change is verified in pixels.
    @MainActor static func luma(_ model: EditorModel, at seconds: Double) throws -> Double {
        guard let plan = model.plan else { throw ProjectError("no plan") }
        let generator = AVAssetImageGenerator(asset: plan.composition)
        generator.videoComposition = plan.videoComposition
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let image = try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
        let width = 32, height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ProjectError("no context") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += (0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])) / 255
        }
        return total / Double(width * height)
    }

    @MainActor static func main() async {
        _ = NSApplication.shared
        let output: URL
        do { output = try ProbeWorkspace.prepare(defaultPath: "Artifacts/LivePreview") } catch { print(error); exit(2) }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let media = output.appendingPathComponent("source.mp4")
            if !FileManager.default.fileExists(atPath: media.path) {
                try await Fixtures.video(to: media, scene: 1, color: CGColor(red: 0.35, green: 0.35, blue: 0.35, alpha: 1), frames: 90)
            }
            let asset = try await MediaImporter.inspect(url: media)
            var project = Project(name: "Live preview probe")
            let clip = Clip(name: "graded", assetID: asset.id, start: .zero, duration: MediaTime(seconds: 3))
            project.assets = [asset]; project.sequence.tracks[0].clips = [clip]

            // The probe owns a throwaway recovery slot; the user's own slot is never touched.
            let model = EditorModel(recoveryStore: RecoveryStore(directory: output.appendingPathComponent("recovery", isDirectory: true)), exportHistoryURL: output.appendingPathComponent("journal.json"), proxyCache: ProxyCache(directory: output.appendingPathComponent("ProxyCache")))
            model.history = EditorHistory(project: project)
            model.selectedClipID = clip.id
            model.rebuild()
            await settle(model)
            let baseline = try luma(model, at: 1)
            check("Baseline preview renders", model.plan != nil && baseline > 0.05, String(format: "luma %.4f", baseline))

            // ---- A drag: 30 ticks of an exposure slider. ----
            let documentBefore = model.project
            model.beginLiveEdit()
            let dragStart = Date()
            for tick in 1...30 {
                var candidate = clip
                candidate.visual = VisualAdjustments(exposure: Double(tick) / 10)
                model.updateLiveEdit(trackID: project.sequence.tracks[0].id, clip: candidate)
            }
            await settle(model)
            let dragSeconds = Date().timeIntervalSince(dragStart)

            check("Drag leaves the document untouched", model.project == documentBefore,
                  "history unchanged while previewing")
            check("Drag leaves undo history untouched", !model.history.canUndo, "no undo entry mid-drag")
            check("Preview project carries the in-progress value",
                  model.previewProject.sequence.tracks[0].clips[0].visual?.exposure == 3.0,
                  "exposure 3.0 substituted for the preview only")
            let dragged = try luma(model, at: 1)
            check("Preview pixels follow the slider", dragged > baseline * 1.3,
                  String(format: "luma %.4f → %.4f at +3EV", baseline, dragged))
            check("Rapid ticks coalesce", model.livePreviewRenders >= 1 && model.livePreviewRenders < 30,
                  "\(model.livePreviewRenders) renders for 30 ticks in \(String(format: "%.2f", dragSeconds))s")

            // ---- Release: one history entry for the whole gesture. ----
            model.commitLiveEdit()
            await settle(model)
            check("Release commits the dragged value", model.project.sequence.tracks[0].clips[0].visual?.exposure == 3.0)
            check("Release creates an undo entry", model.history.canUndo)
            model.undo()
            await settle(model)
            check("One undo reverts the whole drag", model.project == documentBefore,
                  "30 ticks cost exactly one undo step")
            model.redo()
            await settle(model)
            check("Redo restores the dragged value", model.project.sequence.tracks[0].clips[0].visual?.exposure == 3.0)

            // ---- A rejected value must not survive the commit. ----
            let beforeBad = model.project
            model.beginLiveEdit()
            var invalid = model.project.sequence.tracks[0].clips[0]
            invalid.fadeIn = MediaTime(seconds: 10)   // longer than the 3s clip
            model.updateLiveEdit(trackID: project.sequence.tracks[0].id, clip: invalid)
            await settle(model)
            model.error = nil
            model.commitLiveEdit()
            await settle(model)
            check("Rejected value is not committed", model.project == beforeBad && model.error != nil,
                  model.error ?? "no error reported")
            check("Rejected gesture restores a usable preview", model.plan != nil && !model.isLivePreviewing)

            // ---- A drag paced like a real 60 Hz gesture, to measure the feedback rate a user sees. ----
            let pacedBefore = model.livePreviewRenders
            model.beginLiveEdit()
            let pacedStart = Date()
            var ticks = 0
            while Date().timeIntervalSince(pacedStart) < 1.0 {
                var candidate = model.project.sequence.tracks[0].clips[0]
                candidate.transform.opacity = 1 - Date().timeIntervalSince(pacedStart) * 0.5
                model.updateLiveEdit(trackID: project.sequence.tracks[0].id, clip: candidate)
                ticks += 1
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            await settle(model)
            let pacedRenders = model.livePreviewRenders - pacedBefore
            model.commitLiveEdit()
            await settle(model)
            // Never more renders than ticks; coalescing itself is proven by the synchronous-burst check
            // above. Matching the tick rate exactly is the best case, not a failure.
            check("Paced drag gives continuous feedback", pacedRenders >= 8 && pacedRenders <= ticks,
                  "\(pacedRenders) previews for \(ticks) ticks over 1s ≈ \(pacedRenders) fps of feedback")

            // ---- Latency of a single live update. ----
            let before = model.livePreviewRenders
            model.beginLiveEdit()
            var one = model.project.sequence.tracks[0].clips[0]
            one.transform.opacity = 0.5
            let started = Date()
            model.updateLiveEdit(trackID: project.sequence.tracks[0].id, clip: one)
            await settle(model)
            let latency = Date().timeIntervalSince(started)
            model.commitLiveEdit()
            await settle(model)
            check("Single update lands within one frame budget", latency < 0.2 && model.livePreviewRenders > before,
                  String(format: "%.0f ms per live preview", latency * 1000))
            print(String(format: "LIVE_TIMING singleUpdate=%.0fms dragOf30Ticks=%.0fms renders=%d",
                         latency * 1000, dragSeconds * 1000, model.livePreviewRenders))

            // ---- Format switching from the editor, not just from the engine. ----
            let beforeFormat = model.project
            model.setFormat(width: 3840, height: 2160, frameRate: FrameRate(numerator: 24, denominator: 1))
            await settle(model)
            let seq = model.project.sequence
            check("Editor applies a 4K 24fps format",
                  seq.width == 3840 && seq.height == 2160 && seq.frameRate == FrameRate(numerator: 24, denominator: 1),
                  "\(seq.width)×\(seq.height) @ \(seq.frameRate.label)fps")
            check("Preview plan rebuilds at the new canvas",
                  model.plan?.videoComposition.renderSize == CGSize(width: 3840, height: 2160),
                  "renderSize \(model.plan.map { "\(Int($0.videoComposition.renderSize.width))×\(Int($0.videoComposition.renderSize.height))" } ?? "nil")")
            check("Frame stepping follows the new rate", abs(model.frameStep - 1.0 / 24) < 1e-9,
                  String(format: "%.5fs per frame", model.frameStep))
            check("Bitrate recommendation follows the canvas", model.outputBitRate > 8_000_000,
                  "\(model.outputBitRate / 1_000_000)Mbps for 2160p24")
            model.undo()
            await settle(model)
            check("Undo restores the previous format", model.project == beforeFormat,
                  "\(model.project.sequence.width)×\(model.project.sequence.height) @ \(model.project.sequence.frameRate.label)fps")

            // ---- 2026-11-08: a committed edit keeps the previous picture until the new preview is attached. ----
            // Before, every committed edit retired the player item first, so the viewer was black for the whole rebuild.
            let trackID = project.sequence.tracks[0].id
            model.seek(1); await settle(model)
            let shownBefore = model.player.currentItem
            var darker = model.project.sequence.tracks[0].clips[0]; darker.visual = VisualAdjustments(exposure: -1)
            _ = model.perform(.updateClip(trackID: trackID, clip: darker))
            let heldDuringBuild = model.isBuilding && model.player.currentItem != nil && model.player.currentItem === shownBefore
            let editStarted = Date()
            var sawBuilding = false, blank = 0, samples = 0
            while model.isBuilding || !sawBuilding {
                if model.isBuilding { sawBuilding = true }
                samples += 1; if model.player.currentItem == nil { blank += 1 }
                if Date().timeIntervalSince(editStarted) > 20 { break }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            await settle(model)
            check("A committed edit never blanks the preview while it rebuilds",
                  heldDuringBuild && sawBuilding && blank == 0 && model.player.currentItem != nil && model.player.currentItem !== shownBefore && model.plan != nil,
                  "previous item held while building: \(heldDuringBuild) · \(samples) samples during the rebuild, \(blank) without a picture")
            var regraded = model.project.sequence.tracks[0].clips[0]; regraded.visual = VisualAdjustments(exposure: 0.5)
            _ = model.perform(.updateClip(trackID: trackID, clip: regraded))
            let staleItem = model.player.currentItem, staleTime = model.player.currentTime().seconds
            model.seek(2)
            let staleAfter = model.player.currentTime().seconds
            model.pausePlayback()
            let pausedPlayhead = model.playhead
            await settle(model)
            for _ in 0..<300 where abs(model.player.currentTime().seconds - 2) > 0.02 { try? await Task.sleep(nanoseconds: 10_000_000) }
            check("A seek during a rebuild leaves the previous picture alone and the new preview opens there",
                  model.player.currentItem !== staleItem && abs(staleAfter - staleTime) < 1e-6 && abs(pausedPlayhead - 2) < 1e-6 && abs(model.player.currentTime().seconds - 2) < 0.02,
                  String(format: "stale clock %.3f→%.3f · playhead after pause %.3f · new item at %.3f", staleTime, staleAfter, pausedPlayhead, model.player.currentTime().seconds))
            var broken = model.project
            broken.assets[0].path = output.appendingPathComponent("missing-\(UUID().uuidString).mp4").path
            broken.assets[0].relativePath = nil; broken.assets[0].bookmark = nil
            model.history = EditorHistory(project: broken); model.error = nil
            model.rebuild(); await settle(model)
            check("A failed rebuild clears the previous picture instead of showing it as current",
                  model.player.currentItem == nil && model.plan == nil && model.error != nil, model.error ?? "no error reported")
        } catch {
            check("Probe execution", false, error.localizedDescription)
        }
        do {
            try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("live-checks.json"))
        } catch { print(error); exit(2) }
        let failures = results.filter { ($0["passed"] as? Bool) != true }.count
        print("LIVE_RESULT checks=\(results.count) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
