import Foundation
import AppKit
import AVFoundation
import CoreImage
import JHCutCore

/// U5 automatic reframing: subject path on a moving object, smoothing and bounds, keyframes, the rendered crop keeping
/// the subject in view (it is out of view with a centred crop), the editor flow, and shorts that follow the subject.
@main struct ReframeProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    /// Object centre x (0…1) of the moving square at time `t` (left→right in 6 s, then back, repeating).
    static func objectX(_ t: Double) -> Double {
        let phase = t.truncatingRemainder(dividingBy: 12)
        let f = phase < 6 ? phase / 6 : 1 - (phase - 6) / 6
        return 0.15 + 0.7 * f
    }

    static func makeMovingObject(_ url: URL, seconds: Double) async throws {
        try? FileManager.default.removeItem(at: url)
        let width = 640, height = 360, fps: Int32 = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        for k in 0..<Int(seconds * Double(fps)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            let time = Double(k) / Double(fps)
            var image = CIImage(color: CIColor(red: 0.08, green: 0.09, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            let cx = objectX(time) * Double(width)
            image = CIImage(color: CIColor(red: 0.95, green: 0.2, blue: 0.15)).cropped(to: CGRect(x: cx - 45, y: Double(height) / 2 - 45, width: 90, height: 90)).composited(over: image)
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            ctx.render(image, to: buffer!)
            guard adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(k), timescale: fps)) else { throw writer.error ?? ProjectError("frame") }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("moving object movie") }
    }

    /// Horizontal centre (0…1) of the red object in a decoded frame, or nil when it is not visible.
    static func redCentre(_ image: CGImage) -> Double? {
        let w = 108, h = 192; var px = [UInt8](repeating: 0, count: w * h * 4)
        let c = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, count = 0.0
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            if px[i] > 150 && px[i + 1] < 110 { sum += Double(x); count += 1 }
        } }
        return count >= 20 ? (sum / count + 0.5) / Double(w) : nil
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/ReframeProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let movie = root.appendingPathComponent("moving.mov")
        try await makeMovingObject(movie, seconds: 20)
        let asset = try await MediaImporter.inspect(url: movie)

        // ---- Path ----
        let path = try await ReframeAnalyzer.analyze(url: movie, sourceStart: .zero, duration: t(6))
        let errors = path.centers.enumerated().map { abs(Double($0.element.x) - objectX(Double($0.offset) * path.step)) }
        metrics["path.meanError"] = errors.reduce(0, +) / Double(errors.count)
        metrics["path.subjects"] = Dictionary(grouping: path.subjects, by: \.rawValue).mapValues(\.count)
        check("The moving object is found in nearly every sample", path.coverage >= 0.9, "\(Int(path.coverage * 100))% · \(metrics["path.subjects"]!)")
        check("The found centre follows the object (error under 8 % of the width in ≥ 90 % of samples)", Double(errors.filter { $0 < 0.08 }.count) / Double(errors.count) >= 0.9,
              String(format: "mean %.3f", metrics["path.meanError"] as! Double))
        check("Landscape aspect is measured", abs(path.aspect - 16.0 / 9.0) < 0.01)
        let smooth = ReframeAnalyzer.smoothed(path, smoothing: 1)
        let steps = zip(smooth, smooth.dropFirst()).map { abs($1.x - $0.x) }
        check("The smoothed path moves without jumps (≤ 5 % per quarter second)", steps.allSatisfy { $0 <= 0.05 }, String(format: "largest step %.3f", steps.max() ?? 0))
        let jitter = ReframePath(sourceStart: .zero, duration: t(5), step: 0.25, centers: (0..<21).map { CGPoint(x: 0.5 + ($0 % 2 == 0 ? 0.01 : -0.01), y: 0.5) }, subjects: Array(repeating: .face, count: 21), aspect: 16.0 / 9.0)
        check("Small sways inside the dead zone do not move the frame", Set(ReframeAnalyzer.smoothed(jitter, smoothing: 0.5).map(\.x)).count == 1)
        let missing = ReframePath(sourceStart: .zero, duration: t(2), step: 0.5, centers: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.8, y: 0.5), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.82, y: 0.5), CGPoint(x: 0.5, y: 0.5)],
                                  subjects: [.none, .face, .none, .face, .none], aspect: 16.0 / 9.0)
        check("Samples without a subject hold the last known position instead of snapping to the centre", ReframeAnalyzer.smoothed(missing, smoothing: 0.3).allSatisfy { $0.x > 0.7 })
        let canvas = CGSize(width: 1080, height: 1920)
        let edge = ReframeAnalyzer.offset(for: CGPoint(x: 0, y: 0.5), aspect: 16.0 / 9.0, canvas: canvas)
        let limit = (1920 * 16.0 / 9.0 - 1080) / 2
        check("Offsets are clamped so the picture always covers the canvas", abs(Double(edge.x) - limit) < 0.5 && edge.y == 0, "\(edge)")
        check("A subject at the centre needs no offset", ReframeAnalyzer.offset(for: CGPoint(x: 0.5, y: 0.5), aspect: 16.0 / 9.0, canvas: canvas) == .zero)

        // ---- Keyframes and the rendered crop ----
        var project = Project(name: "리프레임"); project.sequence.width = 1080; project.sequence.height = 1920; project.assets = [asset]
        let clip = Clip(name: "가로 영상", assetID: asset.id, duration: t(6))
        project.sequence.tracks[0].clips = [clip]
        let built = ReframeAnalyzer.keyframes(for: clip, path: path, canvas: canvas, smoothing: 1)
        check("Keyframes fill the frame, stay inside the clip and keep the clip's volume", built.base.fill && !built.keyframes.isEmpty && built.keyframes.allSatisfy { $0.time > .zero && $0.time <= clip.duration && $0.transform.fill && $0.volume == clip.volume && abs($0.transform.x) <= limit + 0.5 })
        check("Keyframe times are strictly increasing", zip(built.keyframes, built.keyframes.dropFirst()).allSatisfy { $0.time < $1.time })
        var reframed = project
        reframed.sequence.tracks[0].clips[0].transform = built.base; reframed.sequence.tracks[0].clips[0].keyframes = built.keyframes
        try ProjectValidator.validate(reframed)
        var centred = project; centred.sequence.tracks[0].clips[0].transform.fill = true
        let followOut = root.appendingPathComponent("follow.mp4"), centreOut = root.appendingPathComponent("centre.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: reframed), to: followOut) { _ in }
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: centred), to: centreOut) { _ in }
        let follow = AVURLAsset(url: followOut), centre = AVURLAsset(url: centreOut)
        var followCentres: [Double?] = [], centreCentres: [Double?] = []
        for time in [1.0, 2.0, 3.0, 4.0, 5.0] {
            followCentres.append(redCentre(try AIEditingFixtures.frame(follow, at: time)))
            centreCentres.append(redCentre(try AIEditingFixtures.frame(centre, at: time)))
        }
        metrics["render.follow"] = followCentres.map { $0 ?? -1 }; metrics["render.centre"] = centreCentres.map { $0 ?? -1 }
        check("With reframing the object stays in view near the middle of the vertical frame", followCentres.allSatisfy { $0.map { abs($0 - 0.5) < 0.2 } == true },
              followCentres.map { $0.map { String(format: "%.2f", $0) } ?? "gone" }.joined(separator: " "))
        check("With a centred crop the object leaves the frame at the sides", centreCentres[0] == nil && centreCentres[4] == nil,
              centreCentres.map { $0.map { String(format: "%.2f", $0) } ?? "gone" }.joined(separator: " "))

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: project)
        model.selectedClipID = clip.id; model.selectedClipIDs = [clip.id]
        check("The editor knows the clip is cropped by the vertical canvas", model.reframeMatters(for: asset))
        model.analyzeReframe()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Editor analysis covers the clip and changes nothing", model.reframeAnalysisCoversSelection && model.project == project, model.message)
        check("Applying writes the follow keyframes as one edit", model.applyReframe() && model.history.memoryUsage.undoCount == 1 && (model.project.sequence.tracks[0].clips[0].keyframes?.count ?? 0) > 3, model.message)
        check("Applying again over existing keyframes needs an explicit choice", !model.applyReframe() && model.error != nil); model.error = nil
        check("Replacing on request is allowed", model.applyReframe(replacingKeyframes: true))
        let document = root.appendingPathComponent("Reframe.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Keyframes survive save and reopen", try ProjectStore.load(from: document).sequence == model.project.sequence)
        check("Removing returns to a centred crop as one edit", model.removeReframe() && model.project.sequence.tracks[0].clips[0].keyframes == nil && model.project.sequence.tracks[0].clips[0].transform.x == 0)
        model.undo(); model.undo(); model.undo()
        check("Undo walks back to the original clip", model.project == project)

        // ---- Shorts that follow the subject ----
        var long = project; long.sequence.width = 1920; long.sequence.height = 1080
        long.sequence.tracks[0].clips = [Clip(name: "긴 가로 영상", assetID: asset.id, duration: t(20))]
        model.history = EditorHistory(project: long)
        let longClip = long.sequence.tracks[0].clips[0]
        model.selectedClipID = longClip.id; model.selectedClipIDs = [longClip.id]
        model.analyzeShorts()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        guard case .success(let candidates) = model.shortsCandidates(options: ShortsOptions(targetSeconds: 15, count: 1)), let candidate = candidates.first else {
            check("Shorts candidates exist for the follow test", false); finish(root); return
        }
        model.createShortsFollowingSubject([candidate])
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let shortClip = model.project.sequence.tracks[0].clips.first
        check("A short made with ‘follow the subject’ is vertical and its footage carries follow keyframes", model.project.sequence.width == 1080 && model.project.sequence.height == 1920
              && shortClip?.transform.fill == true && (shortClip?.keyframes?.count ?? 0) > 3 && model.history.memoryUsage.undoCount == 1, model.message + " " + (model.error ?? ""))
        model.undo(); check("One Undo removes the followed short", model.project == long)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("REFRAME_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
