import Accelerate
import Foundation

/// A user-chosen second of source audio. Protected ranges are absolute source seconds
/// corresponding to captions on the timeline, including captions on other tracks.
public struct RoomToneReference: Sendable {
    public let start: MediaTime
    public let protectedRanges: [Range<Double>]

    public init(start: MediaTime, protectedRanges: [Range<Double>] = []) {
        self.start = start
        self.protectedRanges = protectedRanges
    }
}

public struct RoomToneSummary: Codable, Equatable, Sendable {
    public let referenceStart: MediaTime
    public let levelDBFS: Double
}

/// Looks for steady background with a comparable spectrum in every source channel.
/// A reference containing voiced or strongly tonal material should yield no profile.
final class RoomToneMatcher {
    static let invalidReference = "고른 구간의 소리가 너무 작거나 크거나 일정하지 않습니다. 말·음악이 없는 일정한 배경음을 다시 고르세요."
    let summary: RoomToneSummary
    private let profile: [ChannelShape]
    private let spectrum: Spectrum
    private let protected: [Range<Double>]
    private let minimumDuration: Double
    private var protectedIndex = 0
    private var candidateStart: Double?
    private var candidateEnd = 0.0
    private var candidates: [AudioSilenceRegion] = []

    static func prepare(url: URL, selection: RoomToneReference, sourceStart: MediaTime,
                        duration: MediaTime, minimumDuration: Double) async throws -> RoomToneMatcher {
        let start = selection.start.seconds
        let referenceRange = start..<(start + 1)
        guard selection.start >= sourceStart, start + 1 <= sourceStart.seconds + duration.seconds + 1e-9 else {
            throw AudioAnalysisError("원본 1초 이상의 배경음이 남은 위치를 선택하세요.")
        }
        let protected = selection.protectedRanges.sorted { $0.lowerBound < $1.lowerBound }
        guard !protected.contains(where: { $0.overlaps(referenceRange) }) else {
            throw AudioAnalysisError("자막과 겹치지 않는 배경음 1초를 선택하세요.")
        }

        let spectrum = try Spectrum()
        var reference: [[ChannelShape]] = []
        var covered = 0.0
        _ = try await SourcePCM.read(url: url, sourceStart: selection.start, duration: MediaTime(seconds: 1)) { chunk in
            try spectrum.consume(chunk) { interval, shapes in
                covered += interval.upperBound - interval.lowerBound
                reference.append(shapes)
            }
        }
        guard let first = reference.first, reference.count >= 6, covered >= 1 - (Double(spectrum.width) + 1) / spectrum.rate else { throw AudioAnalysisError(invalidReference) }
        let profile = first.indices.map { channel in ChannelShape.average(reference.map { $0[channel] }) }
        let measuredLevel = profile.map(\.level).max() ?? -120
        guard (-64 ... -30).contains(measuredLevel),
              reference.allSatisfy({ matches($0, profile: profile) }) else { throw AudioAnalysisError(invalidReference) }

        return try RoomToneMatcher(profile: profile, protected: protected, minimumDuration: minimumDuration,
                                   summary: RoomToneSummary(referenceStart: selection.start, levelDBFS: measuredLevel))
    }

    private init(profile: [ChannelShape], protected: [Range<Double>], minimumDuration: Double,
                 summary: RoomToneSummary) throws {
        self.profile = profile
        self.protected = protected
        self.summary = summary
        self.minimumDuration = minimumDuration
        spectrum = try Spectrum()
    }

    private static func matches(_ shapes: [ChannelShape], profile: [ChannelShape]) -> Bool {
        guard shapes.count == profile.count else { return false }
        return zip(shapes, profile).allSatisfy { sample, background in
            if background.level < -70 { return sample.level < -70 }
            let distance = zip(sample.bands, background.bands).reduce(0.0) { $0 + abs($1.0 - $1.1) } / 2
            // A brief consonant can look like the reference in RMS and broad frequency bands.
            // Preserve the window if its peak exceeds twice the loudest peak measured in this channel.
            // Short voiced sounds or music can also concentrate energy in just a few FFT bins.
            return abs(sample.level - background.level) <= 2.8 && distance <= 0.16 &&
                   sample.toneFraction < 0.12 && sample.peakRatio < 6.5 &&
                   sample.peakAmplitude <= 2 * background.peakAmplitude
        }
    }

    func append(_ chunk: SourcePCM.Chunk) throws {
        try spectrum.consume(chunk) { interval, shapes in
            while protectedIndex < protected.count && protected[protectedIndex].upperBound <= interval.lowerBound {
                protectedIndex += 1
            }
            if candidateStart != nil && abs(candidateEnd - interval.lowerBound) > 1.5 / chunk.sampleRate {
                try closeCandidate()
            }
            guard (protectedIndex == protected.count || !protected[protectedIndex].overlaps(interval)),
                  Self.matches(shapes, profile: profile) else { try closeCandidate(); return }
            if candidateStart == nil { candidateStart = interval.lowerBound }
            candidateEnd = interval.upperBound
        }
    }

    func finish() throws -> [AudioSilenceRegion] {
        try closeCandidate()
        return candidates
    }

    private func closeCandidate() throws {
        defer { candidateStart = nil }
        guard let begin = candidateStart, candidateEnd - begin >= minimumDuration else { return }
        guard candidates.count < 100_000 else { throw AudioAnalysisError("무음 후보가 너무 많습니다. 분석 범위를 나누세요.") }
        candidates.append(AudioSilenceRegion(start: MediaTime(seconds: begin), duration: MediaTime(seconds: candidateEnd - begin)))
    }

    private struct ChannelShape {
        let level: Double
        let bands: [Double]
        let toneFraction: Double
        let peakRatio: Double
        let peakAmplitude: Double
        static func average(_ frames: [Self]) -> Self {
            let count = Double(frames.count)
            return Self(level: frames.map(\.level).reduce(0, +) / count,
                        bands: (0..<4).map { band in frames.reduce(0.0) { $0 + $1.bands[band] } / count },
                        toneFraction: 0, peakRatio: 0, peakAmplitude: frames.map(\.peakAmplitude).max() ?? 0)
        }
    }

    private final class Spectrum {
        let width = 1024
        let setup: FFTSetup
        var window = [Float](repeating: 0, count: 1024)
        var windowed = [Float](repeating: 0, count: 1024)
        var real = [Float](repeating: 0, count: 512), imaginary = [Float](repeating: 0, count: 512)
        var power = [Float](repeating: 0, count: 512)
        var remainder: [Float] = []
        var nextTime: Double?
        var rate = 0.0
        var channels = 0
        var bandForBin: [Int] = []
        init() throws {
            guard let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)) else { throw AudioAnalysisError(invalidReference) }
            self.setup = setup
            vDSP_hann_window(&window, 1024, Int32(vDSP_HANN_NORM))
        }
        deinit { vDSP_destroy_fftsetup(setup) }

        func consume(_ chunk: SourcePCM.Chunk, windowDone: (Range<Double>, [ChannelShape]) throws -> Void) throws {
            if channels == 0 {
                channels = chunk.channels; rate = chunk.sampleRate
                bandForBin = (0..<(width / 2)).map { index in
                    let hz = Double(index) * rate / Double(width)
                    return hz < 800 ? 0 : hz < 2_400 ? 1 : hz < 6_000 ? 2 : 3
                }
            }
            guard channels == chunk.channels, rate == chunk.sampleRate else { throw AudioAnalysisError(invalidReference) }
            if let nextTime, abs(chunk.start - nextTime) > 1.5 / rate { remainder.removeAll() }
            let start = chunk.start - Double(remainder.count / channels) / rate
            remainder.append(contentsOf: chunk.values)
            nextTime = chunk.start + Double(chunk.values.count / channels) / rate
            let stride = channels * width
            let complete = remainder.count / stride
            try remainder.withUnsafeBufferPointer { buffer in
                for index in 0..<complete {
                    let a = start + Double(index * width) / rate
                    let shapes = (0..<channels).map { channel in shape(buffer.baseAddress! + index * stride + channel) }
                    try windowDone(a..<(a + Double(width) / rate), shapes)
                }
            }
            remainder.removeFirst(complete * stride)
        }

        func shape(_ samples: UnsafePointer<Float>) -> ChannelShape {
            var rms: Float = 0, peak: Float = 0
            vDSP_rmsqv(samples, channels, &rms, vDSP_Length(width))
            vDSP_maxmgv(samples, channels, &peak, vDSP_Length(width))
            vDSP_vmul(samples, channels, window, 1, &windowed, 1, vDSP_Length(width))
            real.withUnsafeMutableBufferPointer { r in imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                windowed.withUnsafeBufferPointer { w in
                    w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: 512) { vDSP_ctoz($0, 2, &split, 1, 512) }
                }
                vDSP_fft_zrip(setup, &split, 1, 10, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, 512)
            }}
            var bands = [Double](repeating: 0, count: 4)
            var highest = 0.0
            for bin in 1..<512 {
                bands[bandForBin[bin]] += Double(power[bin])
                highest = max(highest, Double(power[bin]))
            }
            let total = max(1e-20, bands.reduce(0, +))
            return ChannelShape(level: 20 * log10(max(1e-6, Double(rms))), bands: bands.map { $0 / total },
                                toneFraction: highest / total, peakRatio: Double(peak / max(1e-6, rms)), peakAmplitude: Double(peak))
        }
    }
}
