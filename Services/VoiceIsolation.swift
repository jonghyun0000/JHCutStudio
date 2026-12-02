import Foundation
import AVFoundation
import AudioToolbox

// MARK: - Voice cleanup (U7, 2026-10-31)
//
// Apple's on-device voice isolation (AUSoundIsolation, the same kind of processing as “Voice Isolation” on Apple
// devices) is rendered offline over a clip's source range. Measured here (2026-11-01, loud white noise + hum): about
// 10–13 dB less noise in long pauses in steady state (30–50 dB only right after speech and at a stream start), and
// speech much closer to the clean voice (similarity 0.81 → 0.99). Up to 1 s of real context is processed on both sides. The unit delays its output by tens of milliseconds while
// reporting zero latency, so the delay is measured by cross-correlating input and output and removed exactly; the
// speech level is matched to the original. The result is a new file aligned to the ORIGINAL's timeline (an empty
// edit before the range), so the cleaned sound stays in sync through every connected-clip edit. Nothing is uploaded.
//
// Strength (2026-11-01): on Korean/English system speech mixed with bundled music at 0 dB, similarity to the clean voice
// rose 0.75 → 0.95 at 70 % and → 0.98 at 100 %. On loud real iPhone footage (stadium crowd, PA music, air horns) 100 %
// left speech that local Whisper no longer recognised, while 70 % kept it about as recognisable as the original —
// so the default is 70 % and the user can raise it.

public struct VoiceCleanupOptions: Equatable, Codable, Sendable {
    /// 0…1: how much of the isolated voice replaces the original (1 = background removed as far as possible; the
    /// default 0.7 keeps 30 % of the original so distant speech in loud scenes is not lost).
    public var strength: Double
    /// Gentle clarity EQ after isolation: low cut 80 Hz, −2 dB at 300 Hz, +3 dB at 3.5 kHz.
    public var clarity: Bool
    /// Bring the cleaned speech back to the original speech level (within −3…+6 dB, peaks kept below −1 dBFS).
    public var keepLevel: Bool
    public static let defaultStrength = 0.7
    public init(strength: Double = VoiceCleanupOptions.defaultStrength, clarity: Bool = false, keepLevel: Bool = true) { self.strength = strength; self.clarity = clarity; self.keepLevel = keepLevel }
}

public struct VoiceCleanupReport: Equatable, Codable, Sendable {
    public let delaySamples: Int
    public let delayMeasured: Bool
    public let correlation: Double
    public let gainDB: Double
    public let sampleRate: Double
    public let frames: Int
}

public enum VoiceIsolation {
    public static let sampleRate = 48_000.0
    /// Measured on macOS 27.2 for mono 48 kHz (2026-10-31); used only when a clip has too little voice to measure.
    public static let fallbackDelay = 2704
    public static let maximumSeconds = 20 * 60.0
    static let description = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                                       componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)

    public static var isAvailable: Bool { !AVAudioUnitComponentManager.shared().components(matching: description).isEmpty }

    /// Writes the cleaned range to `destination` (a .mov whose timeline matches the source file). Returns the report.
    public static func process(url: URL, sourceStart: MediaTime, duration: MediaTime, destination: URL, options: VoiceCleanupOptions = VoiceCleanupOptions(),
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> VoiceCleanupReport {
        guard isAvailable else { throw MediaEngineError.unsupported("이 Mac에는 음성 분리 기능(AUSoundIsolation)이 없습니다.") }
        guard url.isFileURL, sourceStart >= .zero, duration > .zero, duration.seconds <= maximumSeconds, (0...1).contains(options.strength) else { throw MediaEngineError.invalid("음성 정리 구간과 강도를 확인하세요.") }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw MediaEngineError.failed("기존 파일을 보호하기 위해 새 이름을 선택하세요.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("JHCutVoice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), isolation = AVAudioUnitEffect(audioComponentDescription: description)
        engine.attach(player); engine.attach(isolation)
        engine.connect(player, to: isolation, format: format)
        if options.clarity {
            let eq = AVAudioUnitEQ(numberOfBands: 3)
            eq.bands[0].filterType = .highPass; eq.bands[0].frequency = 80; eq.bands[0].bypass = false
            eq.bands[1].filterType = .parametric; eq.bands[1].frequency = 300; eq.bands[1].gain = -2; eq.bands[1].bandwidth = 1; eq.bands[1].bypass = false
            eq.bands[2].filterType = .parametric; eq.bands[2].frequency = 3500; eq.bands[2].gain = 3; eq.bands[2].bandwidth = 1; eq.bands[2].bypass = false
            engine.attach(eq); engine.connect(isolation, to: eq, format: format); engine.connect(eq, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(isolation, to: engine.mainMixerNode, format: format)
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 8192)
        if let wetDry = isolation.auAudioUnit.parameterTree?.allParameters.first(where: { $0.address == AUParameterAddress(kAUSoundIsolationParam_WetDryMixPercent) }) {
            wetDry.value = AUValue(options.strength * 100)
        }
        try engine.start(); player.play()
        defer { player.stop(); engine.stop() }
        // Pass 1: render everything (plus a flush) into a temporary float file; keep the first minute of input and output
        // for the delay measurement and accumulate level statistics.
        let raw = work.appendingPathComponent("raw.caf")
        var rawFile: AVAudioFile? = try AVAudioFile(forWriting: raw, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let output = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 8192)!
        let probeLimit = Int(sampleRate * 60)
        var probeIn: [Float] = [], probeOut: [Float] = [], frames = 0
        func render(_ count: Int) throws {
            var left = count
            while left > 0 {
                let chunk = min(8192, left)
                guard try engine.renderOffline(AVAudioFrameCount(chunk), to: output) == .success else { throw MediaEngineError.failed("음성 정리 렌더링에 실패했습니다.") }
                try rawFile?.write(from: output)
                if probeOut.count < probeLimit { probeOut += UnsafeBufferPointer(start: output.floatChannelData![0], count: min(Int(output.frameLength), probeLimit - probeOut.count)) }
                left -= Int(output.frameLength)
            }
        }
        // Up to 1 s of real source audio on each side as context: the unit adapts to its surroundings and should not
        // see an artificial edge inside the range. The result is trimmed back to exactly the range.
        let assetDuration = try await AVURLAsset(url: url).load(.duration).seconds
        let pre = min(1.0, sourceStart.seconds), post = max(0, min(1.0, assetDuration - (sourceStart + duration).seconds))
        let contextStart = MediaTime(seconds: sourceStart.seconds - pre), contextDuration = MediaTime(seconds: duration.seconds + pre + post)
        // 20 ms past the range: clip times are stored in 1/60000 s and may end a few microseconds after the exact sample.
        let requested = Int((duration.seconds * sampleRate).rounded(.up)) + Int(sampleRate * 0.02), offset = Int((pre * sampleRate).rounded())
        let total = contextDuration.seconds
        // The player must always hold input ahead of what is rendered; rendering past the scheduled audio makes the
        // player insert gaps, which shifts (and stretches) the result. Keep `lookahead` frames queued.
        let lookahead = 16_384
        var scheduled = 0, rendered = 0
        _ = try await SourcePCM.read(url: url, sourceStart: contextStart, duration: contextDuration, sampleRate: sampleRate, channels: 1) { chunk in
            try Task.checkCancellation()
            let n = chunk.values.count / max(1, chunk.channels)
            guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
            buffer.frameLength = AVAudioFrameCount(n)
            for i in 0..<n { buffer.floatChannelData![0][i] = chunk.values[i * chunk.channels] }
            if probeIn.count < probeLimit { probeIn += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: min(n, probeLimit - probeIn.count)) }
            player.scheduleBuffer(buffer, completionHandler: nil)
            scheduled += n; frames += n
            if scheduled - lookahead > rendered { try render(scheduled - lookahead - rendered); rendered = scheduled - lookahead }
            progress?(min(0.9, 0.9 * (chunk.start - contextStart.seconds) / max(0.001, total)))
        }
        guard frames > 0 else { throw MediaEngineError.failed("정리할 소리를 읽지 못했습니다.") }
        // Flush the unit's delay with silence.
        let flush = Int(sampleRate * 0.25)
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(flush))!; silence.frameLength = AVAudioFrameCount(flush)
        memset(silence.floatChannelData![0], 0, flush * 4)
        player.scheduleBuffer(silence, completionHandler: nil)
        scheduled += flush
        try render(scheduled - rendered); rendered = scheduled
        // Finalise the temporary file before reading it back (an autoreleased writer may otherwise stay open).
        if #available(macOS 15.0, *) { rawFile?.close() }
        rawFile = nil
        // Delay: coarse search on a smoothed 1 kHz copy, then exact samples around it.
        let (delay, correlation) = measureDelay(input: probeIn, output: probeOut)
        let measured = correlation >= 0.3
        let shift = measured ? delay : fallbackDelay
        // Pass 2: drop the delay, match the speech level, encode.
        let rawRead = try AVAudioFile(forReading: raw)
        let cleaned = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames + flush))!
        try rawRead.read(into: cleaned)
        let samples = Array(UnsafeBufferPointer(start: cleaned.floatChannelData![0], count: Int(cleaned.frameLength)))
        guard frames >= offset + requested - Int(sampleRate * 0.03) else { throw MediaEngineError.failed("정리할 소리가 구간보다 짧습니다.") }
        let first = min(samples.count, shift + offset), last = min(samples.count, shift + offset + requested)
        let aligned = Array(samples[first..<last]) + [Float](repeating: 0, count: max(0, requested - (last - first)))
        var gain = 1.0
        if options.keepLevel {
            let inside = Array(probeIn.dropFirst(offset))
            gain = levelMatch(input: inside, output: Array(aligned.prefix(inside.count)))
            let peak = Double(aligned.map { abs($0) }.max() ?? 0)
            if peak * gain > 0.891 { gain = max(min(1, gain), 0.891 / max(peak, 1e-9)) }   // −1 dBFS
        }
        // Apple Lossless: exact length and timing (AAC adds priming and drops a partial last packet).
        let encoded = work.appendingPathComponent("clean.m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 24]
        do {
            let file = try AVAudioFile(forWriting: encoded, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            var position = 0
            while position < aligned.count {
                try Task.checkCancellation()
                let count = min(65_536, aligned.count - position)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!; buffer.frameLength = AVAudioFrameCount(count)
                for i in 0..<count { buffer.floatChannelData![0][i] = Float(Double(aligned[position + i]) * gain) }
                try file.write(from: buffer); position += count
            }
            if #available(macOS 15.0, *) { file.close() }
        }
        progress?(0.95)
        // Place it on the original's timeline: an empty edit up to `sourceStart`, then the cleaned range.
        let composition = AVMutableComposition()
        let encodedAsset = AVURLAsset(url: encoded)
        guard let source = try await encodedAsset.loadTracks(withMediaType: .audio).first,
              let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MediaEngineError.failed("정리한 소리를 읽지 못했습니다.") }
        let length = CMTime(value: CMTimeValue(requested), timescale: CMTimeScale(sampleRate))
        if sourceStart > .zero { track.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: sourceStart.cmTime)) }
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: min(length, try await encodedAsset.load(.duration))), of: source, at: sourceStart.cmTime)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw MediaEngineError.failed("정리한 소리를 저장하지 못했습니다.") }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".jhcut-voice-\(UUID().uuidString).mov")
        export.outputURL = staging; export.outputFileType = .mov
        await export.export()
        guard export.status == .completed else { try? FileManager.default.removeItem(at: staging); throw export.error ?? MediaEngineError.failed("정리한 소리를 저장하지 못했습니다.") }
        do { try FileManager.default.moveItem(at: staging, to: destination) } catch { try? FileManager.default.removeItem(at: staging); throw error }
        progress?(1)
        return VoiceCleanupReport(delaySamples: shift, delayMeasured: measured, correlation: correlation, gainDB: 20 * log10(gain), sampleRate: sampleRate, frames: requested)
    }

    /// Lag (samples, 0…150 ms) that best aligns `output` to `input`, and the normalised correlation there.
    static func measureDelay(input: [Float], output: [Float]) -> (Int, Double) {
        let n = min(input.count, output.count)
        guard n > Int(sampleRate) else { return (fallbackDelay, 0) }
        func smooth(_ x: [Float], _ step: Int) -> [Double] { stride(from: 0, to: n - step, by: step).map { i in Double(x[i..<(i + step)].reduce(0, +)) / Double(step) } }
        let step = 48, a = smooth(input, step), b = smooth(output, step)
        func correlation(_ x: [Double], _ y: [Double], lag: Int) -> Double {
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in 0..<(x.count - lag) { xy += x[i] * y[i + lag]; xx += x[i] * x[i]; yy += y[i + lag] * y[i + lag] }
            return xy / max(1e-12, (xx * yy).squareRoot())
        }
        let maxLag = Int(0.15 * sampleRate) / step
        var coarse = (lag: 0, value: -1.0)
        for lag in 0...min(maxLag, a.count / 2) { let c = correlation(a, b, lag: lag); if c > coarse.value { coarse = (lag, c) } }
        // Exact samples within ±2 ms, on up to ten seconds around the loudest part of the probe.
        let window = min(n - 2 * 96 - coarse.lag * step, Int(sampleRate * 10))
        guard window > 4800 else { return (coarse.lag * step, coarse.value) }
        var best = (lag: coarse.lag * step, value: -1.0)
        for lag in max(0, coarse.lag * step - 96)...(coarse.lag * step + 96) {
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in 0..<window where i + lag < output.count { let x = Double(input[i]), y = Double(output[i + lag]); xy += x * y; xx += x * x; yy += y * y }
            let c = xy / max(1e-12, (xx * yy).squareRoot())
            if c > best.value { best = (lag, c) }
        }
        return (best.lag, best.value)
    }

    /// Gain that brings the louder (speech) blocks of `output` back to the same level as in `input`, within −3…+6 dB.
    static func levelMatch(input: [Float], output: [Float]) -> Double {
        let block = Int(sampleRate * 0.05), count = min(input.count, output.count) / block
        guard count > 4 else { return 1 }
        var pairs: [(Double, Double)] = []
        for b in 0..<count {
            var si = 0.0, so = 0.0
            for i in (b * block)..<((b + 1) * block) { si += Double(input[i] * input[i]); so += Double(output[i] * output[i]) }
            pairs.append((si, so))
        }
        let loud = pairs.sorted { $0.1 > $1.1 }.prefix(max(1, count / 4))
        let inEnergy = loud.reduce(0) { $0 + $1.0 }, outEnergy = loud.reduce(0) { $0 + $1.1 }
        guard outEnergy > 1e-12, inEnergy > 1e-12 else { return 1 }
        // Input loud blocks still contain the background; compare with the output's share of it conservatively.
        let ratio = (inEnergy / outEnergy).squareRoot()
        return min(pow(10, 6 / 20), max(pow(10, -3 / 20), ratio * 0.9))
    }
}
