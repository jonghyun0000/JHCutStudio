import Foundation
import AVFoundation
import JHCutCore

@main struct RoomToneSilenceProbe {
    struct Check: Codable { let name: String; let passed: Bool }
    static func main() async throws {
        let directory = try ProbeWorkspace.prepare(defaultPath: "Artifacts/RoomToneSilence")
        let rate = 48_000
        let speechURL = directory.appendingPathComponent("quiet-speech.caf")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", speechURL.path, "--data-format=LEI16@48000", "We keep each quiet word in this edit."]
        guard try ProbeSpeech.run(say, timeout: 30, attempts: 1) == 0 else {
            throw NSError(domain: "room-tone-speech-fixture", code: 1)
        }
        let speech = try AVAudioFile(forReading: speechURL)
        let voice = AVAudioPCMBuffer(pcmFormat: speech.processingFormat, frameCapacity: AVAudioFrameCount(speech.length))!
        try speech.read(into: voice)
        guard speech.processingFormat.sampleRate == Double(rate), voice.frameLength > rate / 2 else {
            throw NSError(domain: "room-tone-speech-fixture", code: 2)
        }
        let spoken = voice.floatChannelData![0], speechCount = min(Int(voice.frameLength), rate * 3)
        let maxSpeech = (0..<speechCount).reduce(Float(0)) { max($0, abs(spoken[$1])) }
        guard maxSpeech > 0 else { throw NSError(domain: "room-tone-speech-fixture", code: 3) }
        let url = directory.appendingPathComponent("room-tone-speech-breath-music.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 15))!
        buffer.frameLength = buffer.frameCapacity
        var random: UInt64 = 173
        func noise() -> Float {
            random = random &* 6364136223846793005 &+ 1
            return Float(random >> 40) / 8_388_608 - 1
        }
        // A reproducible 1 ms right-channel transient outside speech, music, breath and protected captions.
        // Start eight samples into a later FFT window, where a Hann window gives an onset little weight.
        let transientSample = rate + 619 * 1024 + 8
        let transientPeak = Double(transientSample + 24) / Double(rate)
        var breath: Float = 0
        var speechPeaks: [Double] = []
        for index in 0..<Int(buffer.frameLength) {
            let time = Double(index) / Double(rate)
            let left = 0.016 * noise()
            var right = 0.016 * noise()
            let speechIndex = index - 4 * rate
            if (0..<speechCount).contains(speechIndex) {
                let word = 0.052 * spoken[speechIndex] / maxSpeech
                right += word
                if abs(word) > 0.026 && (speechPeaks.last.map { time - $0 > 0.04 } ?? true) { speechPeaks.append(time) }
            }
            let transientOffset = index - transientSample
            if (0..<48).contains(transientOffset) {
                let envelope = sin(.pi * Double(transientOffset) / 47)
                let phase = 2 * Double.pi * 480 * Double(transientOffset - 24) / Double(rate)
                right += Float(0.038 * envelope * envelope * cos(phase))
            }
            if (8..<9).contains(time) {
                breath = 0.9 * breath + 0.1 * noise()
                right += 0.14 * Float(sin(.pi * (time - 8))) * breath
            }
            if (10..<12).contains(time) {
                let hz = time < 11 ? 294.0 : 349.0
                right += Float(0.02 * sin(2 * .pi * time * hz) + 0.01 * sin(2 * .pi * time * hz * 1.5))
            }
            buffer.floatChannelData![0][index] = left
            buffer.floatChannelData![1][index] = right
        }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }

        let options = AudioAnalysisOptions(silenceThresholdDBFS: -50, minimumSilenceDuration: 0.6)
        let start = MediaTime(seconds: 1), duration = MediaTime(seconds: 14)
        let ordinary = try await AudioAnalysis.analyze(url: url, sourceStart: start, duration: duration, options: options)
        let protected: Range<Double> = 12.8..<13.8
        let reference = RoomToneReference(start: MediaTime(seconds: 2), protectedRanges: [protected])
        let analysis = try await AudioAnalysis.analyze(url: url, sourceStart: start, duration: duration, options: options, roomTone: reference)
        let regions = analysis.silenceRegions.map { $0.start.seconds..<($0.start + $0.duration).seconds }
        var checks: [Check] = []
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL") \(name)")
            checks.append(Check(name: name, passed: passed))
        }
        check("Fixed detection keeps original -50dBFS behavior in room noise", ordinary.silenceRegions.isEmpty && ordinary.roomTone == nil)
        check("Measured one second of room tone produces reviewable pauses above fixed threshold",
              regions.contains(where: { $0.contains(2.3) }) && regions.contains(where: { $0.contains(7.5) }) &&
              analysis.roomTone.map { $0.referenceStart == reference.start && (-43 ... -37).contains($0.levelDBFS) } == true)
        let missedPeaks = speechPeaks.filter { peak in regions.contains { $0.contains(peak) } }
        print("ROOM_TONE_SPEECH requestedVoice=Samantha frames=\(speechCount) measuredPeaks=\(speechPeaks.count) overlappingPeaks=\(missedPeaks)")
        check("Every measured quiet synthesized speech peak on the second channel is preserved",
              speechPeaks.count > 5 && speechPeaks.allSatisfy { peak in !regions.contains { $0.contains(peak) } })
        check("Short right-channel transient above the reference peak stays outside cut candidates",
              !regions.contains { $0.contains(transientPeak) })
        check("Changing breath texture and musical chords stay outside cut candidates",
              !regions.contains { $0.overlaps(8.3..<8.7) || $0.overlaps(10.1..<11.9) })
        check("Captioned timeline intervals stay protected even over matching room tone", !regions.contains { $0.overlaps(protected) })
        check("Results retain source coordinates, minimum length and source-level measurements",
              regions.allSatisfy { $0.lowerBound >= 1 && $0.upperBound <= 15 && $0.upperBound - $0.lowerBound >= 0.6 } &&
              analysis.frameCount == ordinary.frameCount && abs(analysis.rms - ordinary.rms) < 0.000001)
        for (name, ref) in [
            ("Tonal music cannot serve as a room noise reference", RoomToneReference(start: MediaTime(seconds: 10))),
            ("Captioned reference rejected before candidate generation", RoomToneReference(start: MediaTime(seconds: 12.5), protectedRanges: [protected])),
            ("Incomplete one-second source reference rejected", RoomToneReference(start: MediaTime(seconds: 14.5)))
        ] {
            do { _ = try await AudioAnalysis.analyze(url: url, sourceStart: start, duration: duration, options: options, roomTone: ref); check(name, false) }
            catch let error as AudioAnalysisError { check(name, !error.message.isEmpty) }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(checks).write(to: directory.appendingPathComponent("checks.json"))
        try encoder.encode(analysis).write(to: directory.appendingPathComponent("analysis.json"))
        let failures = checks.filter { !$0.passed }.count
        print("ROOM_TONE_SILENCE_RESULT checks=\(checks.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
