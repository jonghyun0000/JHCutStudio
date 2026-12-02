import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import JHCutCore

/// U9 video scopes and colour match: colour maths, scope bins on known pictures, the match on a re-graded copy of
/// the same footage (rendered through the real compositor), the editor flow (one Undo, save/reopen, existing LUT
/// kept, refusals, cancel) and the exported movie.
@main struct ColorMatchProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    /// Picture with a warm/cool gradient, skin, red, green, blue, yellow patches and a grey ramp, drifting slowly.
    static func writeColorVideo(_ url: URL, seconds: Double, fps: Int32 = 30, width: Int = 320, height: Int = 180) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                                                                          AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
                                                                          AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * Double(fps))
        let patches: [(Double, Double, Double)] = [(0.87, 0.67, 0.55), (0.85, 0.15, 0.12), (0.2, 0.7, 0.25), (0.15, 0.3, 0.85), (0.95, 0.85, 0.2), (0.6, 0.3, 0.7)]
        for f in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let pixel = buffer else { throw ProjectError("pixel buffer") }
            CVPixelBufferLockBaseAddress(pixel, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let time = Double(f) / Double(fps)
            for x in 0..<width {
                let u = Double(x) / Double(width)
                context.setFillColor(CGColor(srgbRed: 0.25 + 0.45 * u, green: 0.3 + 0.2 * u, blue: 0.55 - 0.3 * u, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 1, height: height))
            }
            for (i, c) in patches.enumerated() {
                let dx = 8 * sin(time * 0.9 + Double(i))
                context.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
                context.fill(CGRect(x: 18 + Double(i % 3) * 100 + dx, y: 20 + Double(i / 3) * 70, width: 70, height: 50))
            }
            for s in 0..<10 {
                let v = Double(s) / 9
                context.setFillColor(CGColor(srgbRed: v, green: v, blue: v, alpha: 1))
                context.fill(CGRect(x: s * 32, y: height - 18, width: 32, height: 18))
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            adaptor.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("writer") }
    }

    /// Mean CIE76 ΔE between two equally sized renders (opaque pixels only).
    static func meanDeltaE(_ a: [CGImage], _ b: [CGImage]) -> Double {
        var sum = 0.0, count = 0
        for (x, y) in zip(a, b) {
            let p = ColorMatch.pixels(x, maximumWidth: 96), q = ColorMatch.pixels(y, maximumWidth: 96)
            for (u, v) in zip(p, q) { sum += ColorMatch.deltaE(u, v); count += 1 }
        }
        return count == 0 ? .infinity : sum / Double(count)
    }

    static func solid(_ rgb: (Double, Double, Double), width: Int = 64, height: Int = 36) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/ColorMatchProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // ---- Colour maths ----
        var worst = 0.0
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let c = (Double.random(in: 0...1, using: &generator), Double.random(in: 0...1, using: &generator), Double.random(in: 0...1, using: &generator))
            let back = ColorMatch.rgb(ColorMatch.lab(c))
            worst = max(worst, abs(back.0 - c.0), abs(back.1 - c.1), abs(back.2 - c.2))
        }
        let white = ColorMatch.lab((1, 1, 1)), grey = ColorMatch.lab((0.5, 0.5, 0.5))
        check("sRGB ↔ CIELAB round trip stays within 1/100 of an 8-bit code value; white and mid-grey have their known values", worst < 1.0 / 25_500 && abs(white.0 - 100) < 1e-3 && abs(white.1) < 1e-2 && abs(white.2) < 1e-2 && abs(grey.0 - 53.389) < 0.01,
              String(format: "worst %.2e, white L %.4f, grey L %.3f", worst, white.0, grey.0))
        // ---- Scopes on known pictures ----
        let halves: CGImage = {
            let context = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); context.fill(CGRect(x: 32, y: 0, width: 32, height: 32))
            return context.makeImage()!
        }()
        let scope = ColorScopes.analyze(halves, columns: 64)
        let leftAtZero = (0..<32).allSatisfy { scope.waveform[0 * 64 + $0] == 32 }, rightAtTop = (32..<64).allSatisfy { scope.waveform[255 * 64 + $0] == 32 }
        check("Waveform: a black|white picture puts the left columns at 0 and the right at 100 %", leftAtZero && rightAtTop && scope.pixelCount == 2048)
        check("Clipped highlights and crushed shadows are each half of that picture", abs(scope.clippedHighlights - 0.5) < 1e-9 && abs(scope.crushedShadows - 0.5) < 1e-9)
        let red = ColorScopes.analyze(solid((1, 0, 0)))
        let peak = red.vectorscope.indices.max { red.vectorscope[$0] < red.vectorscope[$1] }!
        let vx = peak % red.vectorSize, vy = peak / red.vectorSize, half = Double(red.vectorSize - 1) / 2
        let angle = atan2(Double(vy) - half, Double(vx) - half) * 180 / .pi
        check("Vectorscope: pure red lands at its standard angle (about 103°) near the edge", abs(angle - 103.4) < 3 && red.parade[0][255 * red.columns] > 0 && red.histograms[0][255] == UInt32(red.pixelCount),
              String(format: "angle %.1f°", angle))
        let ramp: CGImage = {
            let context = CGContext(data: nil, width: 256, height: 8, bitsPerComponent: 8, bytesPerRow: 1024, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for x in 0..<256 { let v = Double(x) / 255; context.setFillColor(CGColor(srgbRed: v, green: v, blue: v, alpha: 1)); context.fill(CGRect(x: x, y: 0, width: 1, height: 8)) }
            return context.makeImage()!
        }()
        let rampScope = ColorScopes.analyze(ramp, columns: 256)
        let diagonal = (0..<256).allSatisfy { x in rampScope.waveform[x * 256 + x] == 8 }
        check("Waveform: a grey ramp is one diagonal line", diagonal)

        // ---- Transfer basics ----
        let neutral = ColorMatch.sample(of: [ramp, solid((0.8, 0.3, 0.2)), solid((0.2, 0.5, 0.8))])!
        let identity = ColorMatch.transfer(from: neutral, to: neutral)
        let identityLUT = ColorMatch.lut(identity, base: nil, name: "same")
        var lutError = 0.0
        for b in 0..<17 { for g in 0..<17 { for r in 0..<17 {
            let i = ((b * 17 + g) * 17 + r) * 4
            lutError = max(lutError, abs(Double(identityLUT.values[i]) - Double(r) / 16), abs(Double(identityLUT.values[i + 1]) - Double(g) / 16), abs(Double(identityLUT.values[i + 2]) - Double(b) / 16))
        } } }
        check("Matching a look to itself bakes an identity LUT", lutError < 2e-3, String(format: "max error %.4f", lutError))
        // A creative .cube LUT, linear in each channel so trilinear lookup between its grid points is exact.
        var cube = "TITLE \"warm\"\nLUT_3D_SIZE 9\n"
        for b in 0..<9 { for g in 0..<9 { for r in 0..<9 { cube += String(format: "%.6f %.6f %.6f\n", 0.05 + 0.95 * Double(r) / 8, Double(g) / 8, Double(b) / 8 * 0.8) } } }
        let warm = try CubeLUT.parse(cube, name: "따뜻하게")
        let folded = ColorMatch.lut(identity, base: warm, name: "same")
        var foldError = 0.0
        for b in 0..<17 { for g in 0..<17 { for r in 0..<17 {
            let i = ((b * 17 + g) * 17 + r) * 4
            let expected = (0.05 + 0.95 * Double(r) / 16, Double(g) / 16, Double(b) / 16 * 0.8)
            foldError = max(foldError, abs(Double(folded.values[i]) - expected.0), abs(Double(folded.values[i + 1]) - expected.1), abs(Double(folded.values[i + 2]) - expected.2))
        } } }
        check("An existing LUT is folded in first (identity match keeps it)", foldError < 0.005, String(format: "max error %.4f", foldError))

        // ---- Match on a re-graded copy of the same footage ----
        let movie = root.appendingPathComponent("colours.mov")
        try await writeColorVideo(movie, seconds: 4)
        var asset = try await MediaImporter.inspect(url: movie); asset.contentHash = try await FileIdentity.sha256(movie)
        var project = Project(name: "색 맞추기"); project.sequence.width = 320; project.sequence.height = 180; project.assets = [asset]
        let reference = Clip(name: "기준 카메라", assetID: asset.id, start: .zero, sourceStart: .zero, duration: t(4))
        var graded = Clip(name: "다른 카메라", assetID: asset.id, start: t(4), sourceStart: .zero, duration: t(4))
        var look = VisualAdjustments(exposure: -0.5, contrast: 0.85, saturation: 0.6); look.temperature = 4300; look.tint = 18
        graded.visual = look
        project.sequence.tracks[0].clips = [reference, graded]
        try ProjectValidator.validate(project)
        let refFrames = try await ColorMatch.renderedFrames(project: project, clip: reference, documentURL: nil, count: 6)
        let before = try await ColorMatch.renderedFrames(project: project, clip: graded, documentURL: nil, count: 6)
        let deltaBefore = meanDeltaE(before, refFrames)

        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: project)
        model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        check("Without a reference the editor explains what to do first", model.colorMatchProblem != nil && model.colorMatchReference == nil, model.colorMatchProblem ?? "")
        model.selectedClipID = reference.id; model.selectedClipIDs = [reference.id]
        model.setColorMatchReference()
        check("The selected clip becomes the reference; matching it to itself is refused", model.colorMatchReferenceID == reference.id && model.colorMatchProblem != nil)
        model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        check("Another picture clip can be matched to it", model.colorMatchProblem == nil, model.colorMatchProblem ?? "")
        model.matchColorToReference(strength: 1)
        model.cancelProductivity()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        check("Cancelling leaves the project unchanged", model.project == project, model.message)
        model.matchColorToReference(strength: 1)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let matchedClip = model.project.sequence.tracks[0].clips.first { $0.id == graded.id }!
        check("The match is stored as the clip's LUT in one Undo step; its other colour settings stay", matchedClip.visual?.lut != nil && matchedClip.visual?.exposure == -0.5 && matchedClip.visual?.temperature == 4300
              && model.history.memoryUsage.undoCount == 1 && (try? ProjectValidator.validate(model.project)) != nil, model.message + " " + (model.error ?? ""))
        let after = try await ColorMatch.renderedFrames(project: model.project, clip: matchedClip, documentURL: nil, count: 6)
        let deltaAfter = meanDeltaE(after, refFrames)
        metrics["deltaE"] = ["before": deltaBefore, "after": deltaAfter]
        check("The re-graded copy is much closer to the reference after matching (mean ΔE at least 70 % lower)", deltaAfter < deltaBefore * 0.3,
              String(format: "ΔE %.2f → %.2f", deltaBefore, deltaAfter))
        let refStats = ColorMatch.sample(of: refFrames)!.statistics, afterStats = ColorMatch.sample(of: after)!.statistics, beforeStats = ColorMatch.sample(of: before)!.statistics
        func toneDistance(_ x: ColorStatistics, _ y: ColorStatistics) -> Double { zip(x.lightness, y.lightness).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(x.lightness.count) }
        let toneBefore = toneDistance(beforeStats, refStats), toneAfter = toneDistance(afterStats, refStats)
        let castBefore = hypot(beforeStats.meanA - refStats.meanA, beforeStats.meanB - refStats.meanB), castAfter = hypot(afterStats.meanA - refStats.meanA, afterStats.meanB - refStats.meanB)
        metrics["tone"] = ["before": toneBefore, "after": toneAfter]; metrics["cast"] = ["before": castBefore, "after": castAfter]
        check("Tone (seven lightness percentiles) and colour cast move to the reference (each at least 70 % closer)", toneAfter < toneBefore * 0.3 && castAfter < castBefore * 0.3,
              String(format: "tone %.2f → %.2f, cast %.2f → %.2f", toneBefore, toneAfter, castBefore, castAfter))
        // The baked LUT must do what the exact transfer does: trilinear lookup error over random colours.
        let bakedTransfer = ColorMatch.transfer(from: ColorMatch.sample(of: before)!, to: ColorMatch.sample(of: refFrames)!)
        let baked = ColorMatch.lut(bakedTransfer, base: nil, name: "baked")
        var lutDelta = 0.0, lutWorst = 0.0
        for _ in 0..<4000 {
            let c = (Double.random(in: 0...1, using: &generator), Double.random(in: 0...1, using: &generator), Double.random(in: 0...1, using: &generator))
            let d = ColorMatch.deltaE(bakedTransfer.apply(c), ColorMatch.lookup(baked, c))
            lutDelta += d; lutWorst = max(lutWorst, d)
        }
        metrics["lutAccuracy"] = ["size": baked.size, "meanDeltaE": lutDelta / 4000, "worstDeltaE": lutWorst]
        check("The 17-point LUT reproduces the exact match (mean ΔE under 1 over random colours)", lutDelta / 4000 < 1, String(format: "mean %.2f, worst %.2f", lutDelta / 4000, lutWorst))
        // Export: the matched clip's half of the movie looks like the reference half.
        let output = root.appendingPathComponent("matched.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: model.project), to: output) { _ in }
        let exported = AVURLAsset(url: output)
        var exportDeltas: [Double] = []
        for time in [0.7, 1.9, 3.1] {
            let a = try AIEditingFixtures.frame(exported, at: time), b = try AIEditingFixtures.frame(exported, at: time + 4)
            exportDeltas.append(meanDeltaE([a], [b]))
        }
        metrics["exportDeltaE"] = exportDeltas
        check("In the exported movie the matched half is as close to the reference half as the render (at least 70 % lower)", exportDeltas.allSatisfy { $0 < deltaBefore * 0.3 }, exportDeltas.map { String(format: "%.2f", $0) }.joined(separator: " "))
        let document = root.appendingPathComponent("Color.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Save and reopen keep the match", try ProjectStore.load(from: document).sequence == model.project.sequence)
        model.undo(); check("One Undo returns to the original look", model.project == project)

        // An existing creative LUT on the target is folded in, and the result still matches.
        var withLUT = project
        withLUT.sequence.tracks[0].clips[1].visual?.lut = warm
        model.history = EditorHistory(project: withLUT)
        model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        let warmBefore = try await ColorMatch.renderedFrames(project: withLUT, clip: withLUT.sequence.tracks[0].clips[1], documentURL: nil, count: 6)
        model.matchColorToReference(strength: 1)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let warmMatched = model.project.sequence.tracks[0].clips[1]
        let warmAfter = try await ColorMatch.renderedFrames(project: model.project, clip: warmMatched, documentURL: nil, count: 6)
        check("With an existing LUT the result still moves to the reference (LUT replaced by the folded match)", warmMatched.visual?.lut?.name != warm.name && meanDeltaE(warmAfter, refFrames) < meanDeltaE(warmBefore, refFrames) * 0.5,
              String(format: "ΔE %.2f → %.2f", meanDeltaE(warmBefore, refFrames), meanDeltaE(warmAfter, refFrames)))
        // Strength 0 leaves the look as it was (the LUT equals the folded original).
        model.history = EditorHistory(project: withLUT)
        model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        model.matchColorToReference(strength: 0)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let zero = try await ColorMatch.renderedFrames(project: model.project, clip: model.project.sequence.tracks[0].clips[1], documentURL: nil, count: 3)
        let zeroBefore = try await ColorMatch.renderedFrames(project: withLUT, clip: withLUT.sequence.tracks[0].clips[1], documentURL: nil, count: 3)
        check("Strength 0 keeps the clip's look", meanDeltaE(zero, zeroBefore) < 1.0, String(format: "ΔE %.2f", meanDeltaE(zero, zeroBefore)))

        // A clip that fades or shows through is measured by its own colours: the match must not depend on it.
        var faint = project
        faint.sequence.tracks[0].clips[1].transform.opacity = 0.3
        faint.sequence.tracks[0].clips[1].fadeIn = t(1)
        model.history = EditorHistory(project: faint)
        model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        model.matchColorToReference(strength: 1)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        let faintClip = model.project.sequence.tracks[0].clips[1]
        var faintOpaque = project; faintOpaque.sequence.tracks[0].clips[1].visual?.lut = faintClip.visual?.lut
        let faintAfter = try await ColorMatch.renderedFrames(project: faintOpaque, clip: faintOpaque.sequence.tracks[0].clips[1], documentURL: nil, count: 6)
        check("A faint or fading clip can be matched and gets the same correction as an opaque one", faintClip.visual?.lut != nil && meanDeltaE(faintAfter, refFrames) < deltaBefore * 0.3 && faintClip.transform.opacity == 0.3,
              (model.error ?? "") + String(format: " ΔE %.2f", meanDeltaE(faintAfter, refFrames)))

        // ---- Refusals ----
        var keyed = project; keyed.sequence.tracks[0].clips[1].visual?.chromaKey = ChromaKey()
        model.history = EditorHistory(project: keyed); model.selectedClipID = graded.id; model.selectedClipIDs = [graded.id]
        check("A clip with a chroma key is refused (the key would change)", model.colorMatchProblem != nil)
        var locked = project; locked.sequence.tracks[0].isLocked = true
        model.history = EditorHistory(project: locked)
        check("A locked track is refused", model.colorMatchProblem != nil)
        var gone = project; gone.sequence.tracks[0].clips.removeFirst()
        model.history = EditorHistory(project: gone)
        check("A deleted reference is no longer offered", model.colorMatchReference == nil && model.colorMatchProblem != nil)
        var titled = project; titled.sequence.tracks[2].clips = [Clip(name: "제목", start: .zero, duration: t(2), title: Title(text: "제목"))]
        model.history = EditorHistory(project: titled); model.selectedClipID = titled.sequence.tracks[2].clips[0].id; model.selectedClipIDs = [model.selectedClipID!]
        check("A title is not a colour-match clip", model.colorMatchSelection == nil && model.colorMatchProblem != nil)

        // ---- Scopes of a rendered frame agree with the picture ----
        let rendered = refFrames[0]
        let renderedScope = ColorScopes.analyze(rendered)
        let pixels = ColorMatch.pixels(rendered, maximumWidth: 512)
        let directLuma = pixels.reduce(0.0) { $0 + 0.2126 * $1.0 + 0.7152 * $1.1 + 0.0722 * $1.2 } / Double(max(1, pixels.count))
        check("Scopes of a rendered frame report its real mean brightness", abs(renderedScope.meanLuma - directLuma) < 0.01 && renderedScope.pixelCount == pixels.count,
              String(format: "%.4f vs %.4f", renderedScope.meanLuma, directLuma))
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("COLOR_MATCH_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
