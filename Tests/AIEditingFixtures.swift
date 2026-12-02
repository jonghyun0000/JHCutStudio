import Foundation
import AVFoundation
import CoreImage
import CoreGraphics
import JHCutCore

/// Test media whose picture and sound encode the source time, so a decoded output frame or audio window
/// reveals which source moment it came from. Shared by the 2026-10-31 editing upgrade probes.
enum AIEditingFixtures {
    static let audioBlockSeconds = 0.5
    static let baseFrequency = 300.0, frequencyStep = 50.0
    /// Frequency of the tone in the block that contains source time `t`.
    static func frequency(atSource t: Double) -> Double { baseFrequency + frequencyStep * floor(t / audioBlockSeconds) }
    static func block(atSource t: Double) -> Int { Int(floor(t / audioBlockSeconds)) }

    /// `.mov` with H.264 Rec.709 picture (brightness rising with time, optional per-scene pattern) and LPCM
    /// mono tone blocks (frequency rising every 0.5 s). `scenes`: start times of new looks (hard cuts).
    static func makeCodedMovie(_ url: URL, seconds: Double, fps: Int32 = 30, width: Int = 320, height: Int = 180,
                               scenes: [Double] = [], flashes: [Double] = [], fades: [(Double, Double)] = [],
                               silence: [(Double, Double)] = [], loud: [(Double, Double)] = []) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        let work = url.deletingLastPathComponent().appendingPathComponent(".fixture-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let video = work.appendingPathComponent("v.mp4"), audio = work.appendingPathComponent("a.wav")
        try await writeVideo(video, seconds: seconds, fps: fps, width: width, height: height, scenes: scenes, flashes: flashes, fades: fades)
        try writeTone(audio, seconds: seconds, silence: silence, loud: loud)
        let composition = AVMutableComposition()
        let v = AVURLAsset(url: video), a = AVURLAsset(url: audio)
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
        guard let vt = try await v.loadTracks(withMediaType: .video).first, let at = try await a.loadTracks(withMediaType: .audio).first,
              let cv = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let ca = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ProjectError("fixture tracks") }
        try cv.insertTimeRange(range, of: vt, at: .zero); try ca.insertTimeRange(range, of: at, at: .zero)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw ProjectError("fixture export") }
        export.outputURL = url; export.outputFileType = .mov
        await export.export()
        guard export.status == .completed else { throw export.error ?? ProjectError("fixture mux failed") }
    }

    /// Luma (0…255) of the base ramp at time t; scenes add a coloured pattern but keep the ramp in the corner.
    static func baseLuma(_ t: Double, seconds: Double) -> Double { 24 + 200 * t / seconds }

    static func writeVideo(_ url: URL, seconds: Double, fps: Int32, width: Int, height: Int, scenes: [Double], flashes: [Double], fades: [(Double, Double)]) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000, AVVideoMaxKeyFrameIntervalKey: 15]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        let frames = Int(seconds * Double(fps))
        let palette: [CIColor] = [CIColor(red: 0.85, green: 0.15, blue: 0.2), CIColor(red: 0.1, green: 0.55, blue: 0.9), CIColor(red: 0.95, green: 0.8, blue: 0.1),
                                  CIColor(red: 0.2, green: 0.75, blue: 0.3), CIColor(red: 0.6, green: 0.2, blue: 0.8), CIColor(red: 0.95, green: 0.5, blue: 0.1)]
        for k in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            let t = Double(k) / Double(fps)
            let v = baseLuma(t, seconds: seconds) / 255
            var image = CIImage(color: CIColor(red: v, green: v, blue: v)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            let scene = scenes.filter { $0 <= t + 1e-9 }.count
            if scene > 0 {
                // Each scene: big coloured block whose position depends on the scene, drifting slowly (camera motion).
                let colour = palette[(scene - 1) % palette.count]
                // A new shot changes the whole frame (tinted background), like a real cut.
                let tint = palette[(scene + 2) % palette.count]
                image = CIImage(color: CIColor(red: tint.red * v * 1.6, green: tint.green * v * 1.6, blue: tint.blue * v * 1.6)).cropped(to: image.extent)
                let drift = CGFloat((t * 6).truncatingRemainder(dividingBy: 20))
                let x = CGFloat((scene * 53) % max(1, width / 2)) + drift, y = CGFloat((scene * 37) % max(1, height / 3))
                image = CIImage(color: colour).cropped(to: CGRect(x: x, y: y, width: CGFloat(width) * 0.55, height: CGFloat(height) * 0.6)).composited(over: image)
                image = CIImage(color: CIColor(red: v, green: v, blue: v)).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 24)).composited(over: image)
            }
            if flashes.contains(where: { abs($0 - t) < 0.5 / Double(fps) }) { image = CIImage(color: .white).cropped(to: image.extent) }
            for fade in fades where t >= fade.0 && t < fade.1 {
                let amount = (t - fade.0) / (fade.1 - fade.0), dark = 1 - min(1, 2 * min(amount, 1 - amount))
                image = image.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: dark, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: dark, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: dark, w: 0)])
            }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            ctx.render(image, to: buffer!)
            guard adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(k), timescale: fps)) else { throw writer.error ?? ProjectError("fixture frame") }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("fixture video") }
    }

    static func writeTone(_ url: URL, seconds: Double, silence: [(Double, Double)], loud: [(Double, Double)] = []) throws {
        let rate = 48_000.0, n = Int(seconds * rate)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                                               AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!; buffer.frameLength = AVAudioFrameCount(n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / rate
            phase += 2 * .pi * frequency(atSource: t) / rate
            let quiet = silence.contains { t >= $0.0 && t < $0.1 }, strong = loud.contains { t >= $0.0 && t < $0.1 }
            buffer.floatChannelData![0][i] = quiet ? 0 : Float((strong ? 0.9 : 0.3) * sin(phase))
        }
        try file.write(from: buffer)
    }

    // MARK: Reading outputs

    static func frame(_ asset: AVAsset, at t: Double) throws -> CGImage {
        let g = AVAssetImageGenerator(asset: asset); g.appliesPreferredTrackTransform = true
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        return try g.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
    }
    /// Mean luma of a small corner patch (the time-coded ramp is kept visible there in every scene).
    static func cornerLuma(_ image: CGImage) -> Double {
        let w = 8, h = 8; var px = [UInt8](repeating: 0, count: w * h * 4)
        let c = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let crop = image.cropping(to: CGRect(x: 2, y: image.height - 22, width: max(4, image.width / 40), height: max(4, image.height / 20))) ?? image
        c.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0; for i in stride(from: 0, to: px.count, by: 4) { sum += Double(px[i]) }
        return sum / Double(w * h)
    }

    /// Mono float PCM of the first audio track (48 kHz), optionally only `range` (seconds).
    static func pcm(_ url: URL, start: Double? = nil, duration: Double? = nil) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ProjectError("no audio") }
        let reader = try AVAssetReader(asset: asset)
        if let start, let duration { reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000), duration: CMTime(seconds: duration, preferredTimescale: 48_000)) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                                                             AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
        reader.add(output); reader.startReading()
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            samples += chunk
        }
        return samples
    }
    /// Frequency (zero crossings) of a 0.16 s window centred on `t`.
    static func frequency(in samples: [Float], at t: Double, rate: Double = 48_000) -> Double {
        let half = Int(0.08 * rate), centre = Int(t * rate)
        let lo = max(1, centre - half), hi = min(samples.count - 1, centre + half)
        guard hi > lo else { return 0 }
        var crossings = 0
        for i in lo...hi where (samples[i - 1] < 0) != (samples[i] < 0) { crossings += 1 }
        return Double(crossings) / 2 / (Double(hi - lo) / rate)
    }
    static func blockFromFrequency(_ f: Double) -> Int { Int(((f - baseFrequency) / frequencyStep).rounded()) }
    /// Largest normalised cross-correlation of `window` (seconds a…b of `x`) against `y` around `centre` (± `search` s).
    static func bestCorrelation(_ x: [Float], from a: Double, to b: Double, in y: [Float], near centre: Double, search: Double, rate: Double = 48_000) -> (value: Double, lag: Double) {
        let lo = Int(a * rate), hi = Int(b * rate)
        guard lo >= 0, hi <= x.count, hi > lo else { return (0, 0) }
        let n = hi - lo
        // Decimate by 4 (12 kHz) for speed; speech correlation survives.
        let step = 4
        let xs = stride(from: lo, to: hi, by: step).map { Double(x[$0]) }
        let xMean = xs.reduce(0, +) / Double(xs.count)
        let xd = xs.map { $0 - xMean }, xNorm = xd.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard xNorm > 1e-9 else { return (0, 0) }
        var best = (value: -1.0, lag: 0.0)
        let first = Int((centre - search) * rate), last = Int((centre + search) * rate)
        var offset = max(0, first)
        while offset <= min(y.count - n, last) {
            let ys = stride(from: offset, to: offset + n, by: step).map { Double(y[$0]) }
            let yMean = ys.reduce(0, +) / Double(ys.count)
            var dot = 0.0, yy = 0.0
            for i in 0..<min(xd.count, ys.count) { let d = ys[i] - yMean; dot += xd[i] * d; yy += d * d }
            if yy > 1e-12 { let value = dot / (xNorm * yy.squareRoot()); if value > best.value { best = (value, Double(offset) / rate - centre) } }
            offset += step
        }
        return best
    }
    /// 32×18 grey thumbnail for frame-to-frame comparisons.
    static func thumbnail(_ image: CGImage, width: Int = 32, height: Int = 18) -> [Double] {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        let c = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .medium; c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var grey: [Double] = []
        grey.reserveCapacity(width * height)
        for i in stride(from: 0, to: px.count, by: 4) {
            let r: Double = 0.299 * Double(px[i]), g: Double = 0.587 * Double(px[i + 1]), b: Double = 0.114 * Double(px[i + 2])
            grey.append(r + g + b)
        }
        return grey
    }
    static func meanDifference(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(max(1, min(a.count, b.count))) }
    static func rms(_ samples: [Float], from a: Double, to b: Double, rate: Double = 48_000) -> Double {
        let lo = max(0, Int(a * rate)), hi = min(samples.count, Int(b * rate))
        guard hi > lo else { return 0 }
        var s = 0.0; for i in lo..<hi { s += Double(samples[i]) * Double(samples[i]) }
        return (s / Double(hi - lo)).squareRoot()
    }
}
