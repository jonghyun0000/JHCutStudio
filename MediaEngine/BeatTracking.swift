import Foundation
import Accelerate

// MARK: - Beat detection (U8, 2026-10-31)
//
// Tempo has an octave ambiguity (a 72 BPM groove with eighth-note hats is also a 144 BPM groove); the editor offers
// ×2 / ÷2 to choose, and the beat phase is placed on the stronger onsets.
//
// Onset strength from spectral flux (log magnitude, half-wave rectified, 23 ms frames / 11.6 ms hop at 22.05 kHz),
// tempo from the autocorrelation of that envelope with a mild preference around 120 BPM, and beat times from dynamic
// programming that balances “on an onset” against “one beat period after the previous beat” (Ellis 2007).

public struct BeatAnalysis: Equatable, Codable, Sendable {
    /// Absolute source times (seconds) of the beats.
    public let beats: [Double]
    public let tempo: Double
    /// 0…1: how clearly the tempo stands out in the onset envelope.
    public let confidence: Double
}

public enum BeatTracking {
    public static let analysisRate = 22_050.0
    static let frame = 1024, hop = 256

    /// Onset strength envelope (one value per hop) of mono samples at `analysisRate`.
    public static func onsetEnvelope(_ samples: [Float]) -> [Float] {
        let n = samples.count
        guard n > frame else { return [] }
        let log2n = vDSP_Length(10)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: frame)
        vDSP_hann_window(&window, vDSP_Length(frame), Int32(vDSP_HANN_NORM))
        let half = frame / 2
        var previous = [Float](repeating: 0, count: half)
        var envelope: [Float] = [], lowEnvelope: [Float] = []
        envelope.reserveCapacity(n / hop); lowEnvelope.reserveCapacity(n / hop)
        // Low band (≈ 20–260 Hz at 22.05 kHz): kick drum and bass usually mark the beat itself, so this band decides
        // the beat phase when off-beat hi-hats or plucks are as strong as the beat in the full band.
        let lowBins = 1...12
        var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
        var windowed = [Float](repeating: 0, count: frame), magnitude = [Float](repeating: 0, count: half)
        var start = 0
        while start + frame <= n {
            samples.withUnsafeBufferPointer { buffer in
                vDSP_vmul(buffer.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(frame))
            }
            real.withUnsafeMutableBufferPointer { r in imag.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                windowed.withUnsafeBufferPointer { w in
                    w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(half))
            } }
            // log(1 + 1000·|X|) compresses dynamics so quiet and loud music behave alike.
            var flux: Float = 0, lowFlux: Float = 0
            for k in 1..<half {
                let value = logf(1 + 1000 * magnitude[k] / Float(frame))
                let rise = value - previous[k]
                if rise > 0 { flux += rise; if lowBins.contains(k) { lowFlux += rise } }
                previous[k] = value
            }
            envelope.append(flux); lowEnvelope.append(lowFlux)
            start += hop
        }
        let full = detrended(envelope), low = detrended(lowEnvelope)
        // Equal parts full band and low band (each normalised).
        let combined = zip(full, low).map { 0.5 * $0 + 0.5 * $1 }
        let peak = combined.max() ?? 0
        return peak > 0 ? combined.map { $0 / peak } : combined
    }

    /// Removes the slowly varying level (local mean over ~0.5 s), keeps positive peaks, normalises to 0…1.
    static func detrended(_ envelope: [Float]) -> [Float] {
        let span = Int(0.5 * analysisRate / Double(hop))
        var prefix = [Float](repeating: 0, count: envelope.count + 1)
        for i in envelope.indices { prefix[i + 1] = prefix[i] + envelope[i] }
        let cleaned = envelope.indices.map { i -> Float in
            let a = max(0, i - span), b = min(envelope.count, i + span + 1)
            return max(0, envelope[i] - (prefix[b] - prefix[a]) / Float(b - a))
        }
        let peak = cleaned.max() ?? 0
        return peak > 0 ? cleaned.map { $0 / peak } : cleaned
    }

    /// Tempo (BPM) and confidence from the envelope's autocorrelation, 60–200 BPM, log-Gaussian preference at 120 BPM.
    public static func tempo(of envelope: [Float]) -> (bpm: Double, confidence: Double) {
        let hopSeconds = Double(hop) / analysisRate
        let minLag = Int((60.0 / 200.0) / hopSeconds), maxLag = Int((60.0 / 60.0) / hopSeconds)
        guard envelope.count > maxLag * 4 else { return (120, 0) }
        var energy: Float = 0; vDSP_svesq(envelope, 1, &energy, vDSP_Length(envelope.count))
        guard energy > 0 else { return (120, 0) }
        var scores: [(lag: Int, value: Double)] = []
        for lag in minLag...maxLag {
            var dot: Float = 0
            vDSP_dotpr(envelope, 1, Array(envelope[lag...]), 1, &dot, vDSP_Length(envelope.count - lag))
            let bpm = 60 / (Double(lag) * hopSeconds)
            let prior = exp(-0.5 * pow(log2(bpm / 120) / 0.9, 2))
            scores.append((lag, Double(dot / energy) * prior))
        }
        guard var best = scores.max(by: { $0.value < $1.value }) else { return (120, 0) }
        // A gentle preference for 80–160 BPM when the other octave is nearly as strong.
        func score(atLag lag: Int) -> Double? { scores.first { $0.lag == lag }?.value }
        let bestBPM = 60 / (Double(best.lag) * hopSeconds)
        if bestBPM < 80, let faster = score(atLag: best.lag / 2), faster >= 0.6 * best.value { best = (best.lag / 2, faster) }
        else if bestBPM > 160, let slower = score(atLag: best.lag * 2), slower >= 0.6 * best.value { best = (best.lag * 2, slower) }
        // Parabolic refinement of the lag.
        var lag = Double(best.lag)
        if let i = scores.firstIndex(where: { $0.lag == best.lag }), i > 0, i + 1 < scores.count {
            let a = scores[i - 1].value, b = scores[i].value, c = scores[i + 1].value
            let denominator = a - 2 * b + c
            if denominator != 0 { lag += 0.5 * (a - c) / denominator }
        }
        let mean = scores.map(\.value).reduce(0, +) / Double(scores.count)
        let confidence = max(0, min(1, (best.value - mean) / max(1e-9, best.value)))
        return (60 / (lag * hopSeconds), confidence)
    }

    /// Beat positions (envelope indices) by dynamic programming with tightness `tightness`.
    public static func beats(in envelope: [Float], bpm: Double, tightness: Double = 100) -> [Int] {
        let hopSeconds = Double(hop) / analysisRate
        let period = 60 / bpm / hopSeconds
        let n = envelope.count
        guard n > Int(period * 2) else { return [] }
        var score = envelope.map(Double.init), back = [Int](repeating: -1, count: n)
        let lo = Int((period * 0.5).rounded()), hi = Int((period * 2).rounded())
        for i in 0..<n {
            var best = -Double.infinity, from = -1
            for gap in lo...hi where i - gap >= 0 {
                let penalty = -tightness * pow(log(Double(gap) / period), 2)
                let candidate = score[i - gap] + penalty
                if candidate > best { best = candidate; from = i - gap }
            }
            if from >= 0, best > 0 { score[i] += best; back[i] = from }
        }
        // Start from the best score in the last period and walk back.
        let tail = max(0, n - Int(period.rounded()))
        guard var i = (tail..<n).max(by: { score[$0] < score[$1] }) else { return [] }
        var path: [Int] = [i]
        while back[i] >= 0 { i = back[i]; path.append(i) }
        return path.reversed()
    }

    /// Measured on synthetic drums at 90/120/128 BPM (2026-10-31): flux peaks this much before the attack.
    static let onsetLead = 0.0126

    /// Full analysis of mono samples at `analysisRate`, times relative to the first sample plus `offset`.
    /// `tempo` forces a tempo (the ×2 / ÷2 choice); otherwise it is estimated.
    public static func analyze(_ samples: [Float], offset: Double = 0, tempo forced: Double? = nil) -> BeatAnalysis {
        let envelope = onsetEnvelope(samples)
        var (bpm, confidence) = tempo(of: envelope)
        if let forced, (30...300).contains(forced) { bpm = forced }
        let hopSeconds = Double(hop) / analysisRate
        // Frame i covers samples [i·hop, i·hop + frame); the rise is centred between frames i−1 and i.
        let times = beats(in: envelope, bpm: bpm).map { offset + Double($0) * hopSeconds + Double(frame) / 2 / analysisRate - Double(hop) / 2 / analysisRate + onsetLead }
        return BeatAnalysis(beats: times, tempo: bpm, confidence: confidence)
    }
}
