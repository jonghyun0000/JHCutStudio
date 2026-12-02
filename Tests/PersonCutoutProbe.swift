import Foundation
import AppKit
import AVFoundation
import CoreImage
import Vision
@testable import JHCutCore

/// U11 person cut-out. Generated footage has no people, so the geometry, transparency, timing, sound and editor flow are
/// checked with a supplied matte of known shape; the real segmenter is exercised for its refusal here and on real people in
/// the real-footage suite.
@main struct PersonCutoutProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    /// RGBA of a frame (y from the top), not premultiplied in the sampled means below.
    struct Pixels {
        let width: Int, height: Int, data: [UInt8]
        init(_ image: CGImage) {
            width = image.width; height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            data = bytes
        }
        /// Mean alpha 0…1 and un-premultiplied colour 0…1 of a region given as fractions of the picture (y from the top).
        func region(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> (alpha: Double, r: Double, g: Double, b: Double) {
            var a = 0.0, r = 0.0, g = 0.0, b = 0.0, n = 0.0
            for y in Int(y0 * Double(height))..<max(Int(y0 * Double(height)) + 1, Int(y1 * Double(height))) {
                for x in Int(x0 * Double(width))..<max(Int(x0 * Double(width)) + 1, Int(x1 * Double(width))) {
                    let i = (min(height - 1, y) * width + min(width - 1, x)) * 4
                    a += Double(data[i + 3]); r += Double(data[i]); g += Double(data[i + 1]); b += Double(data[i + 2]); n += 1
                }
            }
            let scale = max(a, 1)
            return (a / n / 255, r / scale, g / scale, b / scale)
        }
    }

    static func frame(_ asset: AVAsset, at time: Double, composition: AVVideoComposition? = nil) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// Stored landscape, shown rotated: stored left half red (shown on top), right half blue (shown at the bottom).
    static func writeRotated(_ url: URL, seconds: Double) async throws {
        let width = 320, height = 180
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                                                                          AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for f in 0..<Int(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!), space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.setFillColor(CGColor(srgbRed: 0.85, green: 0.1, blue: 0.1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.85, alpha: 1)); context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: 30))
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("rotated fixture") }
    }

    static func writeSolidImage(_ url: URL, _ rgb: (Double, Double, Double), width: Int = 320, height: Int = 180) throws {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
    }

    /// Matte buffer with white rectangles (x, y, width, height in pixels from the top-left).
    static func maskBuffer(width: Int, height: Int, blocks: [(Int, Int, Int, Int)]) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, nil, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let row = CVPixelBufferGetBytesPerRow(buffer!), p = CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height { memset(p + y * row, 0, width) }
        for b in blocks { for y in b.1..<(b.1 + b.3) { memset(p + y * row + b.0, 255, b.2) } }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }
    static func sum(_ buffer: CVPixelBuffer, _ x: Range<Int>, _ y: Range<Int>) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBytesPerRow(buffer), p = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var total = 0
        for j in y { for i in x { total += Int(p[j * row + i]) } }
        return total
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/PersonCutoutProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // ---- Matte clean-up on known shapes ----
        for (width, height) in [(384, 512), (1512, 2016)] {
            let scale = width / 384
            let big = (20 * scale, 200 * scale, 150 * scale, 250 * scale), second = (200 * scale, 220 * scale, 140 * scale, 230 * scale), sign = (300 * scale, 30 * scale, 40 * scale, 40 * scale)
            let cleaned = try PersonCutoutRenderer.removingSmallRegions(maskBuffer(width: width, height: height, blocks: [big, second, sign]))
            let signLeft = sum(cleaned, (sign.0 - 6 * scale)..<(sign.0 + sign.2 + 6 * scale), (sign.1 - 6 * scale)..<(sign.1 + sign.3 + 6 * scale))
            let personKept = sum(cleaned, big.0..<(big.0 + big.2), big.1..<(big.1 + big.3)) == big.2 * big.3 * 255 && sum(cleaned, second.0..<(second.0 + second.2), second.1..<(second.1 + second.3)) == second.2 * second.3 * 255
            check("\(width)×\(height) matte: a separate small region (a sign) goes without a trace; both people stay whole", signLeft == 0 && personKept, "sign residue \(signLeft)")
        }

        // ---- Copy of a range, with a matte of known shape: left half of the upright picture ----
        let seconds = 6.0
        let movie = root.appendingPathComponent("source.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: seconds)
        let sourceBefore = try await FileIdentity.sha256(movie)
        let leftHalf: PersonMatteSource = .custom { picture, _ in
            let e = picture.extent
            return CIImage(color: .white).cropped(to: CGRect(x: e.minX, y: e.minY, width: e.width / 2, height: e.height))
                .composited(over: CIImage(color: .black).cropped(to: e))
        }
        let copy = root.appendingPathComponent("cut.mov")
        let report = try await PersonCutoutRenderer.process(url: movie, sourceStart: t(2), duration: t(2), destination: copy, matte: leftHalf)
        check("Every frame of the 2 s range is processed", report.frames == 60 && report.framesWithPerson == 60 && abs(report.meanCoverage - 0.5) < 0.02, "\(report.frames) frames, coverage \(String(format: "%.3f", report.meanCoverage))")
        let copyAsset = AVURLAsset(url: copy)
        let copyTrack = try await copyAsset.loadTracks(withMediaType: .video)[0]
        let codec = try await copyTrack.load(.formatDescriptions).first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
        let hasAlpha = try await copyTrack.load(.formatDescriptions).first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_Depth) as? Int }
        let duration = try await copyAsset.load(.duration).seconds
        let size = try await copyTrack.load(.naturalSize)
        metrics["copy"] = ["duration": duration, "depth": hasAlpha ?? 0]
        check("The copy is HEVC with alpha at the source's size, ending just past the range on the source's timeline", codec == kCMVideoCodecType_HEVC && size == CGSize(width: 320, height: 180) && abs(duration - 4.02) < 0.04, String(format: "%.3f s, %.0f×%.0f", duration, size.width, size.height))
        var reader = try AVAssetReader(asset: copyAsset)
        let output = AVAssetReaderTrackOutput(track: copyTrack, outputSettings: nil); reader.add(output); reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(sample) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) } }
        times.sort()
        let sourceFrameTimes = stride(from: 60, to: 120, by: 1).map { Double($0) / 30 }
        check("Frame times are the source's own, after one transparent lead-in frame", times.count == 61 && times[0] == 0 && zip(times.dropFirst(), sourceFrameTimes).allSatisfy { abs($0 - $1) < 1e-3 }, "\(times.count) frames, first \(times.prefix(2))")
        let lead = Pixels(try await frame(copyAsset, at: 1)), inside = Pixels(try await frame(copyAsset, at: 3))
        check("Before the range everything is transparent", lead.region(0, 0, 1, 1).alpha < 0.002, String(format: "alpha %.4f", lead.region(0, 0, 1, 1).alpha))
        let keep = inside.region(0.05, 0.1, 0.45, 0.9), drop = inside.region(0.55, 0.1, 0.95, 0.9)
        check("Inside the range the kept half is opaque and the rest transparent", keep.alpha > 0.99 && drop.alpha < 0.01, String(format: "kept %.3f, removed %.3f", keep.alpha, drop.alpha))
        // Colour: compared with the source frame at the same moment, away from the cut.
        let sourceFrame = Pixels(try await frame(AVURLAsset(url: movie), at: 3))
        let same = sourceFrame.region(0.05, 0.1, 0.45, 0.9)
        let difference = ColorMatch.deltaE((same.r, same.g, same.b), (keep.r, keep.g, keep.b))
        metrics["keptDeltaE"] = difference
        check("Kept pixels keep their colour (mean ΔE under 2 against the source)", difference < 2, String(format: "ΔE %.2f", difference))
        let originalSound = try await AIEditingFixtures.pcm(movie, start: 2, duration: 2), copiedSound = try await AIEditingFixtures.pcm(copy, start: 2, duration: 2)
        let soundMatch = AIEditingFixtures.bestCorrelation(originalSound, from: 0.5, to: 1.5, in: copiedSound, near: 0.5, search: 0.02)
        check("The copy carries the source's sound for the range, in sync", soundMatch.value > 0.99 && abs(soundMatch.lag) < 0.002, String(format: "correlation %.4f, lag %.4f s", soundMatch.value, soundMatch.lag))
        check("The source file is untouched", try await FileIdentity.sha256(movie) == sourceBefore)

        let copyHasAlpha = await PersonCutoutRenderer.hasAlpha(copy), sourceHasAlpha = await PersonCutoutRenderer.hasAlpha(movie)
        check("The copy reports transparency after the final mux; the source does not", copyHasAlpha && !sourceHasAlpha)

        // ---- A half-transparent matte: premultiplied edges must blend to the true mix, not go dark ----
        let halfCopy = root.appendingPathComponent("half.mov")
        let half: PersonMatteSource = .custom { picture, _ in CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: picture.extent) }
        _ = try await PersonCutoutRenderer.process(url: movie, sourceStart: t(2), duration: t(0.5), destination: halfCopy, matte: half)
        let halfBackdrop = root.appendingPathComponent("half-backdrop.png"); try writeSolidImage(halfBackdrop, (0.1, 0.8, 0.3))
        let halfAsset = try await MediaImporter.inspect(url: halfCopy), halfBack = try await MediaImporter.inspect(url: halfBackdrop), plainSource = try await MediaImporter.inspect(url: movie)
        var halfProject = Project(name: "반투명"); halfProject.sequence.width = 320; halfProject.sequence.height = 180; halfProject.assets = [halfAsset, halfBack, plainSource]
        halfProject.sequence.tracks[0].clips = [Clip(name: "배경", assetID: halfBack.id, start: .zero, sourceStart: .zero, duration: t(0.5))]
        halfProject.sequence.tracks[1].clips = [Clip(name: "사본", assetID: halfAsset.id, start: .zero, sourceStart: t(2), duration: t(0.5))]
        // The same mix made the other way: the source at 50 % opacity over the same backdrop, through the same compositor.
        var mixProject = halfProject
        var mixClip = Clip(name: "원본", assetID: plainSource.id, start: .zero, sourceStart: t(2), duration: t(0.5)); mixClip.transform.opacity = 0.5
        mixProject.sequence.tracks[1].clips = [mixClip]
        let halfPlan = try await TimelineRenderer.build(project: halfProject), mixPlan = try await TimelineRenderer.build(project: mixProject)
        let halfShown = Pixels(try await frame(halfPlan.composition, at: 0.25, composition: halfPlan.videoComposition)).region(0.2, 0.2, 0.8, 0.8)
        let mixShown = Pixels(try await frame(mixPlan.composition, at: 0.25, composition: mixPlan.videoComposition)).region(0.2, 0.2, 0.8, 0.8)
        let mixDelta = ColorMatch.deltaE((halfShown.r, halfShown.g, halfShown.b), (mixShown.r, mixShown.g, mixShown.b))
        metrics["halfAlphaDeltaE"] = mixDelta
        // Not vacuous: the mix must differ from both ingredients.
        let halfSource = Pixels(try await frame(AVURLAsset(url: movie), at: 2.25)).region(0.2, 0.2, 0.8, 0.8)
        let fromBackdrop = ColorMatch.deltaE((halfShown.r, halfShown.g, halfShown.b), (0.1, 0.8, 0.3)), fromSource = ColorMatch.deltaE((halfShown.r, halfShown.g, halfShown.b), (halfSource.r, halfSource.g, halfSource.b))
        metrics["halfAlpha"] = ["shown": [halfShown.r, halfShown.g, halfShown.b], "opacityMix": [mixShown.r, mixShown.g, mixShown.b], "source": [halfSource.r, halfSource.g, halfSource.b], "fromBackdrop": fromBackdrop, "fromSource": fromSource]
        check("A half-transparent matte blends like 50 % opacity of the source (no dark or bright edges from alpha handling)", mixDelta < 3 && fromBackdrop > 5 && fromSource > 5,
              String(format: "ΔE %.3f to the opacity mix; %.1f from the backdrop, %.1f from the source; shown %.3f %.3f %.3f, mix %.3f %.3f %.3f", mixDelta, fromBackdrop, fromSource, halfShown.r, halfShown.g, halfShown.b, mixShown.r, mixShown.g, mixShown.b))

        // ---- A rotated source: the matte is given upright and the copy keeps stored size and rotation ----
        let rotated = root.appendingPathComponent("rotated.mov"); try await writeRotated(rotated, seconds: 1)
        let topHalf: PersonMatteSource = .custom { picture, _ in
            let e = picture.extent   // Upright; Core Image's y goes up, so the top half is the upper y range.
            return CIImage(color: .white).cropped(to: CGRect(x: e.minX, y: e.midY, width: e.width, height: e.height / 2)).composited(over: CIImage(color: .black).cropped(to: e))
        }
        let rotatedCopy = root.appendingPathComponent("rotated-cut.mov")
        _ = try await PersonCutoutRenderer.process(url: rotated, sourceStart: .zero, duration: t(1), destination: rotatedCopy, matte: topHalf)
        let rotatedAsset = AVURLAsset(url: rotatedCopy), rotatedTrack = try await rotatedAsset.loadTracks(withMediaType: .video)[0]
        let storedSize = try await rotatedTrack.load(.naturalSize), storedTransform = try await rotatedTrack.load(.preferredTransform)
        let originalTransform = try await AVURLAsset(url: rotated).loadTracks(withMediaType: .video)[0].load(.preferredTransform)
        let shown = Pixels(try await frame(rotatedAsset, at: 0.5))
        let upper = shown.region(0.1, 0.05, 0.9, 0.45), lower = shown.region(0.1, 0.55, 0.9, 0.95)
        check("A rotated source keeps its stored size and rotation; the upright matte lands on the right part of the picture", storedSize == CGSize(width: 320, height: 180) && storedTransform == originalTransform && shown.width == 180 && shown.height == 320
              && upper.alpha > 0.99 && lower.alpha < 0.01 && upper.r > 0.7 && upper.b < 0.25, String(format: "top alpha %.3f red %.2f, bottom alpha %.3f", upper.alpha, upper.r, lower.alpha))

        // ---- Refusals and cancellation ----
        let nobody = root.appendingPathComponent("nobody.mov")
        var noPerson = ""
        do { _ = try await PersonCutoutRenderer.process(url: movie, sourceStart: t(1), duration: t(0.5), destination: nobody) } catch { noPerson = "\(error)" }
        check("Apple's real segmenter finds nobody in generated footage: refused with no file", noPerson.contains("사람을 찾지 못했습니다") && !FileManager.default.fileExists(atPath: nobody.path), noPerson)
        var existing = false
        do { _ = try await PersonCutoutRenderer.process(url: movie, sourceStart: t(1), duration: t(0.5), destination: copy, matte: leftHalf) } catch { existing = true }
        var tooLong = false
        do { _ = try await PersonCutoutRenderer.process(url: movie, sourceStart: .zero, duration: t(PersonCutoutRenderer.maximumSeconds + 1), destination: root.appendingPathComponent("long.mov"), matte: leftHalf) } catch { tooLong = true }
        check("An existing destination and an over-long range are refused", existing && tooLong)
        let cancelled = root.appendingPathComponent("cancelled.mov")
        let job = Task { try await PersonCutoutRenderer.process(url: movie, sourceStart: .zero, duration: t(seconds), destination: cancelled, matte: leftHalf) }
        job.cancel()
        let cancelledResult = await job.result
        var wasCancelled = false
        if case .failure = cancelledResult { wasCancelled = true }
        check("Cancelling leaves no file", wasCancelled && !FileManager.default.fileExists(atPath: cancelled.path))

        // ---- Editor ----
        let backdropURL = root.appendingPathComponent("backdrop.png"); try writeSolidImage(backdropURL, (0.1, 0.8, 0.3))
        var asset = try await MediaImporter.inspect(url: movie); asset.contentHash = sourceBefore
        let backdrop = try await MediaImporter.inspect(url: backdropURL)
        var project = Project(name: "배경 제거"); project.sequence.width = 320; project.sequence.height = 180; project.assets = [asset, backdrop]
        var clip = Clip(name: "사람", assetID: asset.id, start: .zero, sourceStart: t(1), duration: t(2)); clip.playbackRate = PlaybackRate(numerator: 2, denominator: 1)
        project.sequence.tracks[0].clips = [Clip(name: "배경", assetID: backdrop.id, start: .zero, sourceStart: .zero, duration: t(2))]
        project.sequence.tracks[1].clips = [clip]
        try ProjectValidator.validate(project)
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"), proxyCache: ProxyCache(directory: root.appendingPathComponent("ProxyCache")))
        model.generatedMediaRoot = root.appendingPathComponent("Generated")
        model.personMatteOverride = leftHalf
        model.history = EditorHistory(project: project)
        model.selectedClipID = clip.id; model.selectedClipIDs = [clip.id]
        check("The editor offers it for a video clip", model.personCutoutProblem == nil, model.personCutoutProblem ?? "")
        model.cutOutPerson(quality: .balanced); model.cancelProductivity()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: model.generatedMediaRoot.path)) ?? []).filter { !$0.hasPrefix("._") }
        check("Cancelling in the editor leaves the project unchanged and no file behind", model.project == project && leftovers.isEmpty, leftovers.joined(separator: ","))
        model.cutOutPerson(quality: .balanced)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        let cutClip = model.project.sequence.tracks[1].clips[0]
        let cutAsset = model.project.assets.first { $0.id == cutClip.assetID }
        check("The clip switches to the copy in one Undo step; its times and speed stay", cutAsset?.name.contains("배경 제거") == true && cutClip.sourceStart == clip.sourceStart && cutClip.duration == clip.duration && cutClip.playbackRate == clip.playbackRate && model.history.memoryUsage.undoCount == 1,
              model.message + " " + (model.error ?? ""))
        check("The copy is recorded as generated media of this project", cutAsset.flatMap { GeneratedMediaRegistry.record(for: URL(fileURLWithPath: $0.path)) }.map { $0.purpose == .personCutout && $0.projectID == project.id && $0.sourceStart == 1 } == true)
        // Exported: the kept half shows the source at the right media moment (brightness encodes time), the rest the backdrop.
        let exportURL = root.appendingPathComponent("composed.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: model.project), to: exportURL) { _ in }
        let exported = AVURLAsset(url: exportURL)
        let composed = Pixels(try await frame(exported, at: 1))
        let person = composed.region(0.05, 0.1, 0.45, 0.9), behind = composed.region(0.55, 0.1, 0.95, 0.9)
        let plainFrame = Pixels(try await frame(AVURLAsset(url: movie), at: 3))
        let plainLeft = plainFrame.region(0.05, 0.1, 0.45, 0.9)
        let personDelta = ColorMatch.deltaE((person.r, person.g, person.b), (plainLeft.r, plainLeft.g, plainLeft.b)), behindDelta = ColorMatch.deltaE((behind.r, behind.g, behind.b), (0.1, 0.8, 0.3))
        metrics["composite"] = ["personDeltaE": personDelta, "backdropDeltaE": behindDelta]
        check("In the exported movie (through a 2× clip) the kept half is the right moment of the source and the backdrop shows through the rest", personDelta < 3 && behindDelta < 3, String(format: "person ΔE %.2f, backdrop ΔE %.2f", personDelta, behindDelta))
        // A later trim to before the processed range shows what is below, and does not fail.
        var trimmed = model.project
        trimmed.sequence.tracks[1].clips[0].sourceStart = t(0.2); trimmed.sequence.tracks[1].clips[0].playbackRate = nil
        try ProjectValidator.validate(trimmed)
        let trimmedURL = root.appendingPathComponent("trimmed.mp4")
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: trimmed), to: trimmedURL) { _ in }
        let early = Pixels(try await frame(AVURLAsset(url: trimmedURL), at: 0.2)).region(0.05, 0.1, 0.95, 0.9)
        check("Trimming to before the processed range shows the layer below instead of failing", ColorMatch.deltaE((early.r, early.g, early.b), (0.1, 0.8, 0.3)) < 3, String(format: "ΔE %.2f", ColorMatch.deltaE((early.r, early.g, early.b), (0.1, 0.8, 0.3))))
        // Source-keyed data keeps its meaning on the copy.
        var masked = model.project
        masked.sequence.tracks[1].clips[0].privacyMasks = [PrivacyMask(name: "영역", effect: .solid, shape: .rectangle, padding: 0, regions: [PrivacyRegion(time: 1, centerX: 0.25, centerY: 0.5, width: 0.2, height: 0.3)])]
        let maskedPlan = try await TimelineRenderer.build(project: masked)
        let maskedFrame = Pixels(try await frame(maskedPlan.composition, at: 1, composition: maskedPlan.videoComposition))
        let hidden = maskedFrame.region(0.2, 0.4, 0.3, 0.6)
        check("A privacy mask keyed by source time still works on the copy", hidden.r + hidden.g + hidden.b < 0.1, String(format: "hidden area %.3f %.3f %.3f", hidden.r, hidden.g, hidden.b))
        // Paths that re-encode to H.264 must not flatten the copy.
        let reversedBefore = model.project
        model.reverseSelectedClip()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        check("Reversing a transparent copy is refused with a reason, not flattened", model.project == reversedBefore && model.error?.contains("배경을 제거한") == true, model.error ?? "")
        model.error = nil
        let proxyRoot = model.project.assets.first { $0.id == cutClip.assetID }
        model.generateProxies()
        while model.proxyBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        check("A transparent copy gets no H.264 proxy; preview stays on the file itself", proxyRoot.map { model.proxyURLs[$0.id] == nil } == true, model.proxyStatus + " " + (model.error ?? ""))
        model.proxyURLs = [:]; model.proxyEnabled = false
        let document = root.appendingPathComponent("Cutout.jhcut"); try ProjectStore.save(model.project, to: document)
        check("Save and reopen keep the cut-out", try ProjectStore.load(from: document).sequence == model.project.sequence)
        model.undo(); check("One Undo returns to the original clip", model.project == project)
        var title = project; title.sequence.tracks[2].clips = [Clip(name: "제목", start: .zero, duration: t(2), title: Title(text: "제목"))]
        model.history = EditorHistory(project: title); model.selectedClipID = title.sequence.tracks[2].clips[0].id; model.selectedClipIDs = [model.selectedClipID!]
        check("A title is not offered", model.personCutoutProblem != nil)
        var photo = project; model.history = EditorHistory(project: photo); model.selectedClipID = photo.sequence.tracks[0].clips[0].id; model.selectedClipIDs = [model.selectedClipID!]
        check("A photo is not offered (this tool is for video)", model.personCutoutProblem != nil)
        photo.sequence.tracks[1].isLocked = true; model.history = EditorHistory(project: photo); model.selectedClipID = clip.id; model.selectedClipIDs = [clip.id]
        check("A locked track is refused", model.personCutoutProblem != nil)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("PERSON_CUTOUT_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
