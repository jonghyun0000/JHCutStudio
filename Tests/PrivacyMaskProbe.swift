import Foundation
import AppKit
import AVFoundation
import CoreImage
import JHCutCore

/// U6 privacy masks: timing model, validation and document compatibility, rendered pixels (inside changed, outside
/// untouched) for mosaic / blur / black, a rotated portrait source, source-time alignment under trim and speed,
/// Vision object tracking of a moving region, and the editor flow.
@main struct PrivacyMaskProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    /// Checkerboard (fine, high contrast) with an optional red square moving left → right over `seconds`.
    static func makePattern(_ url: URL, seconds: Double, width: Int = 640, height: Int = 360, rotate: Bool = false, movingSquare: Bool = false) async throws {
        try? FileManager.default.removeItem(at: url)
        let fps: Int32 = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000]])
        if rotate { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        let board = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 6, "inputColor0": CIColor(red: 0.9, green: 0.9, blue: 0.9), "inputColor1": CIColor(red: 0.1, green: 0.1, blue: 0.1), "inputSharpness": 1])!.outputImage!
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        for k in 0..<Int(seconds * Double(fps)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var image = board
            if movingSquare {
                let x = (0.15 + 0.7 * Double(k) / (seconds * Double(fps))) * Double(width)
                image = CIImage(color: CIColor(red: 0.95, green: 0.15, blue: 0.1)).cropped(to: CGRect(x: x - 40, y: Double(height) / 2 - 40, width: 80, height: 80)).composited(over: image)
            }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            ctx.render(image, to: buffer!)
            guard adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(k), timescale: fps)) else { throw writer.error ?? ProjectError("frame") }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("pattern") }
    }

    /// Full-resolution grey pixels of a decoded frame (top row first).
    static func pixels(_ image: CGImage) -> (values: [Double], width: Int, height: Int) {
        let w = image.width, h = image.height; var px = [UInt8](repeating: 0, count: w * h * 4)
        let c = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var values = [Double](repeating: 0, count: w * h)
        for i in 0..<(w * h) { values[i] = (Double(px[i * 4]) + Double(px[i * 4 + 1]) + Double(px[i * 4 + 2])) / 3 }
        return (values, w, h)
    }
    /// Mean absolute difference inside and outside a normalised rect (lower-left origin), with a margin left out.
    static func difference(_ a: CGImage, _ b: CGImage, inside rect: CGRect, margin: Double = 0.04) -> (inside: Double, outside: Double) {
        let p = pixels(a), q = pixels(b)
        var inSum = 0.0, inCount = 0.0, outSum = 0.0, outCount = 0.0
        let grown = rect.insetBy(dx: -margin, dy: -margin), shrunk = rect.insetBy(dx: margin, dy: margin)
        for y in 0..<p.height { for x in 0..<p.width {
            let u = (Double(x) + 0.5) / Double(p.width), v = 1 - (Double(y) + 0.5) / Double(p.height)
            let d = abs(p.values[y * p.width + x] - q.values[y * p.width + x])
            if shrunk.contains(CGPoint(x: u, y: v)) { inSum += d; inCount += 1 } else if !grown.contains(CGPoint(x: u, y: v)) { outSum += d; outCount += 1 }
        } }
        return (inSum / max(1, inCount), outSum / max(1, outCount))
    }
    static func render(_ project: Project, at time: Double, root: URL, name: String) async throws -> CGImage {
        let url = root.appendingPathComponent(name + ".mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: project), to: url) { _ in }
        return try AIEditingFixtures.frame(AVURLAsset(url: url), at: time)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/PrivacyMaskProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // ---- Timing model ----
        let fixed = PrivacyMask(name: "고정", regions: [PrivacyRegion(time: 2, centerX: 0.3, centerY: 0.4, width: 0.2, height: 0.2)])
        check("A single region is fixed for the whole clip", fixed.region(at: 0) == fixed.regions[0] && fixed.region(at: 99) == fixed.regions[0])
        let moving = PrivacyMask(name: "길", holdSeconds: 0.5, regions: [PrivacyRegion(time: 1, centerX: 0.2, centerY: 0.5, width: 0.1, height: 0.1),
                                                                       PrivacyRegion(time: 1.4, centerX: 0.6, centerY: 0.5, width: 0.3, height: 0.1),
                                                                       PrivacyRegion(time: 5, centerX: 0.9, centerY: 0.5, width: 0.1, height: 0.1)])
        let middle = moving.region(at: 1.2)
        check("A path is interpolated between close samples", middle.map { abs($0.centerX - 0.4) < 1e-9 && abs($0.width - 0.2) < 1e-9 } == true)
        check("Across a long gap the region is absent (a face that left)", moving.region(at: 3) == nil && moving.region(at: 1.6) != nil && moving.region(at: 4.8) != nil)
        check("Before the first and after the last sample it ends after half the hold time", moving.region(at: 0.8) != nil && moving.region(at: 0.6) == nil && moving.region(at: 5.2) != nil && moving.region(at: 5.4) == nil)
        var off = moving; off.enabled = false
        check("A disabled mask is never applied", off.region(at: 1.2) == nil)
        // ---- A face that is briefly not detected (real footage, 2026-11-06: one person became three tracks) ----
        func path(_ from: Double, _ to: Double, x: Double, size: Double = 0.1) -> [PrivacyRegion] {
            stride(from: from, through: to + 1e-9, by: 0.1).map { PrivacyRegion(time: $0, centerX: x, centerY: 0.4, width: size, height: size) }
        }
        let rejoined = PrivacyAnalyzer.joinTracks([path(0, 5.1, x: 0.10), path(6.6, 8.5, x: 0.11), path(9.4, 20, x: 0.10), path(0, 20, x: 0.8)], step: 0.1)
        let left = rejoined.first { $0[0].centerX < 0.5 }.map { PrivacyMask(name: "왼쪽", regions: $0) }
        let uncovered = stride(from: 0.0, through: 20.0, by: 0.05).filter { left?.region(at: $0) == nil }
        check("A face that was briefly not detected is joined into one mask with no unmasked moment", rejoined.count == 2 && uncovered.isEmpty && left?.validationProblem == nil, "\(rejoined.count) tracks, \(uncovered.count) uncovered samples")
        let bridged = left?.region(at: 5.8)
        check("The joined gap is covered on the path between, at least as large as the face", bridged.map { $0.width >= 0.1 && $0.height >= 0.1 && abs($0.centerX - 0.105) < 0.01 } == true, "\(String(describing: bridged))")
        check("A face that reappears far away is not joined", PrivacyAnalyzer.joinTracks([path(0, 3, x: 0.1), path(4, 6, x: 0.8)], step: 0.1).count == 2)
        let gone = PrivacyAnalyzer.joinTracks([path(0, 3, x: 0.1), path(5.5, 8, x: 0.1)], step: 0.1)
        check("A face gone longer than the bridge time stays a separate mask", gone.count == 2 && PrivacyMask(name: "g", regions: gone[0]).region(at: 4.5) == nil)
        check("Two faces on screen at the same time are never joined", PrivacyAnalyzer.joinTracks([path(0, 3, x: 0.10), path(1, 4, x: 0.15)], step: 0.1).count == 2)
        var bad = 0
        for mask in [PrivacyMask(name: "x", strength: 2, regions: fixed.regions), PrivacyMask(name: "x", regions: []), PrivacyMask(name: "x", regions: [fixed.regions[0], fixed.regions[0]]),
                     PrivacyMask(name: "x", regions: [PrivacyRegion(time: 0, centerX: 3, centerY: 0.5, width: 0.1, height: 0.1)])] where mask.validationProblem != nil { bad += 1 }
        check("Out-of-range strength, empty paths, repeated times and far-away regions are invalid", bad == 4, "\(bad)/4")

        // ---- Document ----
        let movie = root.appendingPathComponent("pattern.mov"); try await makePattern(movie, seconds: 6)
        let asset = try await MediaImporter.inspect(url: movie)
        var project = Project(name: "가리기"); project.sequence.width = 640; project.sequence.height = 360; project.assets = [asset]
        let clip = Clip(name: "패턴", assetID: asset.id, duration: t(6))
        project.sequence.tracks[0].clips = [clip]
        var masked = project
        let area = CGRect(x: 0.25, y: 0.5, width: 0.2, height: 0.3)
        masked.sequence.tracks[0].clips[0].privacyMasks = [PrivacyMask(name: "영역 1", shape: .rectangle, padding: 0, regions: [PrivacyRegion(time: 0, centerX: area.midX, centerY: area.midY, width: area.width, height: area.height)])]
        try ProjectValidator.validate(masked)
        let document = root.appendingPathComponent("Masked.jhcut"); try ProjectStore.save(masked, to: document)
        check("Masks survive save and reopen", try ProjectStore.load(from: document).sequence == masked.sequence)
        let raw = try String(contentsOf: document, encoding: .utf8)
        try raw.replacingOccurrences(of: "\"holdSeconds\"", with: "\"futureField\" : 1, \"holdSeconds\"").write(to: root.appendingPathComponent("Future.jhcut"), atomically: true, encoding: .utf8)
        var rejected = false; do { _ = try ProjectStore.load(from: root.appendingPathComponent("Future.jhcut")) } catch { rejected = true }
        check("An unknown key inside a mask is refused instead of silently dropped", rejected)
        var onAudio = project
        let tone = root.appendingPathComponent("tone.wav"); try AIEditingFixtures.writeTone(tone, seconds: 2, silence: [])
        let toneAsset = try await MediaImporter.inspect(url: tone); onAudio.assets.append(toneAsset)
        var audioClip = Clip(name: "소리", assetID: toneAsset.id, duration: t(2)); audioClip.privacyMasks = masked.sequence.tracks[0].clips[0].privacyMasks
        onAudio.sequence.tracks[3].clips = [audioClip]
        var audioRejected = false; do { try ProjectValidator.validate(onAudio) } catch { audioRejected = true }
        check("Masks on an audio clip are refused", audioRejected)

        // ---- Rendered pixels ----
        let plain = try await render(project, at: 2, root: root, name: "plain")
        for effect in PrivacyEffect.allCases {
            var p = masked; p.sequence.tracks[0].clips[0].privacyMasks![0].effect = effect
            let frame = try await render(p, at: 2, root: root, name: "masked-\(effect.rawValue)")
            let d = difference(frame, plain, inside: area)
            metrics["pixels.\(effect.rawValue)"] = ["inside": d.inside, "outside": d.outside]
            check("\(effect.rawValue): the pattern is hidden inside the region and untouched outside", d.inside > 40 && d.outside < 2, String(format: "inside %.1f, outside %.2f", d.inside, d.outside))
        }
        // Rotated portrait source: the region is defined in what the viewer sees.
        let portrait = root.appendingPathComponent("portrait.mov"); try await makePattern(portrait, seconds: 3, rotate: true)
        let portraitAsset = try await MediaImporter.inspect(url: portrait)
        var tall = Project(name: "세로"); tall.sequence.width = 360; tall.sequence.height = 640; tall.assets = [portraitAsset]
        tall.sequence.tracks[0].clips = [Clip(name: "세로", assetID: portraitAsset.id, duration: t(3))]
        var tallMasked = tall
        let corner = CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.2)
        tallMasked.sequence.tracks[0].clips[0].privacyMasks = [PrivacyMask(name: "위", shape: .rectangle, padding: 0, regions: [PrivacyRegion(time: 0, centerX: corner.midX, centerY: corner.midY, width: corner.width, height: corner.height)])]
        let tallPlain = try await render(tall, at: 1, root: root, name: "tall-plain"), tallFrame = try await render(tallMasked, at: 1, root: root, name: "tall-masked")
        let td = difference(tallFrame, tallPlain, inside: corner)
        check("On a rotated portrait clip the hidden area is where the viewer sees it (top left)", td.inside > 40 && td.outside < 2, String(format: "inside %.1f, outside %.2f", td.inside, td.outside))
        // Source-time alignment: trimmed by 2 s and played at 2×, a mask present only around source 3 s appears at 0.5 s.
        var timed = project
        timed.sequence.tracks[0].clips[0].sourceStart = t(2); timed.sequence.tracks[0].clips[0].duration = t(2); timed.sequence.tracks[0].clips[0].playbackRate = PlaybackRate(numerator: 2, denominator: 1)
        timed.sequence.tracks[0].clips[0].privacyMasks = [PrivacyMask(name: "순간", shape: .rectangle, padding: 0, holdSeconds: 0.4,
            regions: [PrivacyRegion(time: 2.9, centerX: area.midX, centerY: area.midY, width: area.width, height: area.height), PrivacyRegion(time: 3.1, centerX: area.midX, centerY: area.midY, width: area.width, height: area.height)])]
        var timedPlain = timed; timedPlain.sequence.tracks[0].clips[0].privacyMasks = nil
        let output = root.appendingPathComponent("timed.mp4"), outputPlain = root.appendingPathComponent("timed-plain.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: timed), to: output) { _ in }
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: timedPlain), to: outputPlain) { _ in }
        let at = difference(try AIEditingFixtures.frame(AVURLAsset(url: output), at: 0.5), try AIEditingFixtures.frame(AVURLAsset(url: outputPlain), at: 0.5), inside: area)
        let later = difference(try AIEditingFixtures.frame(AVURLAsset(url: output), at: 1.5), try AIEditingFixtures.frame(AVURLAsset(url: outputPlain), at: 1.5), inside: area)
        check("After a trim and 2× speed the mask still appears at its source moment (0.5 s) and not later", at.inside > 40 && later.inside < 2, String(format: "at 0.5 s %.1f, at 1.5 s %.1f", at.inside, later.inside))

        // ---- Following a moving region ----
        let square = root.appendingPathComponent("square.mov"); try await makePattern(square, seconds: 6, movingSquare: true)
        let start = PrivacyRegion(time: 3, centerX: 0.5, centerY: 0.5, width: 80.0 / 640, height: 80.0 / 360)
        let path = try await PrivacyAnalyzer.track(url: square, region: start, at: t(3), start: .zero, end: t(6))
        let errors = path.map { abs($0.centerX - (0.15 + 0.7 * $0.time / 6)) }
        metrics["tracking.samples"] = path.count; metrics["tracking.meanError"] = errors.reduce(0, +) / Double(max(1, errors.count))
        check("Object tracking follows the moving square backwards and forwards from the playhead", path.count >= 60 && (path.first?.time ?? 9) < 1 && (path.last?.time ?? 0) > 5 && Double(errors.filter { $0 < 0.05 }.count) / Double(errors.count) >= 0.9,
              String(format: "%d samples %.2f–%.2f s, mean error %.3f", path.count, path.first?.time ?? -1, path.last?.time ?? -1, metrics["tracking.meanError"] as! Double))
        check("The tracked path is in time order and valid as a mask", PrivacyMask(name: "따라가기", regions: path).validationProblem == nil)

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        var squareProject = project; let squareAsset = try await MediaImporter.inspect(url: square); squareProject.assets = [squareAsset]
        squareProject.sequence.tracks[0].clips = [Clip(name: "사각형", assetID: squareAsset.id, duration: t(6))]
        model.history = EditorHistory(project: squareProject)
        let squareClip = squareProject.sequence.tracks[0].clips[0]
        model.selectedClipID = squareClip.id; model.selectedClipIDs = [squareClip.id]
        check("Adding an area is one edit", model.addPrivacyRegion() && model.history.memoryUsage.undoCount == 1 && model.project.sequence.tracks[0].clips[0].privacyMasks?.count == 1)
        var mask = model.project.sequence.tracks[0].clips[0].privacyMasks![0]
        mask.regions[0] = start; mask.effect = .blur
        check("Moving it and changing the effect is one edit each", model.updatePrivacyMask(mask) && model.history.memoryUsage.undoCount == 2)
        model.seek(3)
        model.trackPrivacyMask(mask.id)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let tracked = model.project.sequence.tracks[0].clips[0].privacyMasks?.first
        check("Following from the playhead turns the area into a path over the clip", (tracked?.regions.count ?? 0) > 60 && model.history.memoryUsage.undoCount == 3,
              "regions \(tracked?.regions.count ?? 0), undo \(model.history.memoryUsage.undoCount), playhead \(model.playhead), " + model.message + " " + (model.error ?? ""))
        check("Removing it is one edit", model.removePrivacyMask(mask.id) && model.project.sequence.tracks[0].clips[0].privacyMasks == nil)
        model.undo(); model.undo(); model.undo(); model.undo()
        check("Undo returns to the clip without masks", model.project == squareProject)
        var locked = squareProject; locked.sequence.tracks[0].isLocked = true; model.history = EditorHistory(project: locked)
        check("A locked track refuses masks", !model.addPrivacyRegion() && model.project == locked)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("PRIVACY_MASK_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
