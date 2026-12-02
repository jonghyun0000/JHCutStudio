import Foundation
import AVFoundation
import AudioToolbox

/// A single-use export job. Only one encoder runs at a time within a job; cancellation is safe from
/// any thread and takes effect within a fraction of a second, even while AVFoundation is blocked
/// inside a read.
///
/// Audio and video are pulled from two separate readers on their own queues. With one reader and one
/// pulling thread, a call waiting for the next video frame could stay blocked forever (seen once in a
/// 180-second real-footage export: `copyNextSampleBuffer` never returned at 73.6%), and neither the
/// old 60-second watchdog nor Cancel could run, because both lived on that same blocked thread.
/// A supervisor that never blocks now watches the attempt; when no sample is appended for
/// `stallTimeout`, the attempt is abandoned and the export restarts from the beginning with fresh
/// readers and writer, up to `maximumAttempts` in total. AVFoundation offers no safe way to unblock
/// the stuck call from another thread, so an abandoned attempt's reader is left to finish on its own.
public final class ExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var started = false
    private var restarts = 0
    private var restartHandler: (@Sendable (Int, Int) -> Void)?
    private let minimumFreeSpaceOverride: Int64?
    /// Seconds without a single appended sample before an attempt counts as stalled.
    public let stallTimeout: TimeInterval
    /// Total attempts, the first one included, before a stall is reported as a failure.
    public let maximumAttempts: Int
    public enum Codec: String, CaseIterable, Codable, Sendable { case h264, hevc, proRes422
        public var label: String { switch self { case .h264: return "H.264 · 호환성"; case .hevc: return "HEVC · 고효율"; case .proRes422: return "ProRes 422 · 편집용" } }
        public var fileExtension: String { self == .proRes422 ? "mov" : "mp4" }
        var avCodec: AVVideoCodecType { switch self { case .h264: return .h264; case .hevc: return .hevc; case .proRes422: return .proRes422 } }
    }
    private let codec: Codec
    private let videoBitRate: Int
    /// Tiers, not a free-form number: the encoder is validated at these rates only. The upper tiers
    /// exist for 4K, where 8Mbps is not a usable picture.
    public static let supportedVideoBitRates = [4_000_000, 8_000_000, 16_000_000, 24_000_000, 40_000_000, 64_000_000]

    /// Quality relative to the canvas, since a fixed Mbps means something different at 1080 and 4K.
    public enum Quality: String, CaseIterable, Sendable { case small, standard, high }

    /// Nearest supported tier for a canvas, from bits-per-pixel-per-frame targets that hold across
    /// resolutions. Rounds to a tier so the exporter's validation stays a closed set.
    public static func recommendedBitRate(width: Int, height: Int, fps: Double, quality: Quality = .standard) -> Int {
        let bitsPerPixel: Double
        switch quality {
        case .small: return supportedVideoBitRates.first ?? 4_000_000
        case .standard: bitsPerPixel = 0.10
        case .high: bitsPerPixel = 0.20
        }
        let target = Double(max(1, width * height)) * max(1, fps) * bitsPerPixel
        return supportedVideoBitRates.min { abs(Double($0) - target) < abs(Double($1) - target) } ?? 8_000_000
    }
    /// Raises the preflight threshold for controlled low-space tests; it never bypasses the normal minimum.
    /// `stallTimeout` and `maximumAttempts` keep their defaults in the app; tests shorten them.
    public init(minimumFreeSpaceOverride: Int64? = nil, videoBitRate: Int = 8_000_000, codec: Codec = .h264,
                stallTimeout: TimeInterval = 60, maximumAttempts: Int = 3) {
        self.codec = codec; self.minimumFreeSpaceOverride = minimumFreeSpaceOverride; self.videoBitRate = videoBitRate
        self.stallTimeout = max(0.5, stallTimeout); self.maximumAttempts = max(1, maximumAttempts)
    }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    /// Stalled attempts that were abandoned and restarted.
    public var restartCount: Int { lock.lock(); defer { lock.unlock() }; return restarts }
    /// Called on the export queue when a stalled attempt is abandoned: (attempt starting now, maximum).
    public var onRestart: (@Sendable (Int, Int) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return restartHandler }
        set { lock.lock(); restartHandler = newValue; lock.unlock() }
    }
    private func begin() throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw MediaEngineError.cancelled }
        guard !started else { throw MediaEngineError.invalid("새 출력을 위해 새 작업을 만드세요.") }
        started = true
    }
    public func export(plan: RenderPlan, to destination: URL, progress: @escaping (Double) -> Void) async throws {
        guard Self.supportedVideoBitRates.contains(videoBitRate) else {
            throw MediaEngineError.invalid("지원 출력 비트레이트는 4, 8, 16, 24, 40, 64Mbps입니다.")
        }
        guard !plan.usesProxyMedia else { throw MediaEngineError.invalid("프록시 미리보기는 출력할 수 없습니다. 원본 미디어로 출력 계획을 만드세요.") }
        try begin()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue(label: "studio.jhcut.export", qos: .userInitiated).async {
                    do { try self.run(plan: plan, to: destination, progress: progress); continuation.resume() }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { self.cancel() })
    }
    /// Preserve existing sample timestamps and content. This is a bounded silence pad,
    /// not recovery of the resampler's missing signal or permission to conceal a larger gap.
    static func resamplingTail(from end: CMTime, until target: CMTime,
                                       format: CMAudioFormatDescription) throws -> CMSampleBuffer? {
        guard end.isNumeric, target.isNumeric, end < target,
              target - end <= CMTime(value: 1, timescale: 1_000),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return nil }
        let audio = description.pointee
        guard audio.mFormatID == kAudioFormatLinearPCM, audio.mSampleRate == 48_000,
              audio.mChannelsPerFrame == 2, audio.mBitsPerChannel == 16,
              audio.mBytesPerFrame == 4 else { return nil }
        let first = CMTimeConvertScale(end, timescale: 48_000, method: .roundHalfAwayFromZero)
        // The mixer uses the output sample clock; do not cover a fractional timestamp error.
        guard CMTimeCompare(first, end) == 0 else { return nil }
        let finish = CMTimeConvertScale(target, timescale: 48_000, method: .roundHalfAwayFromZero)
        let frames = Int(finish.value - first.value)
        guard frames > 0, frames <= 48 else { return nil }
        let bytes = frames * Int(audio.mBytesPerFrame)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block, CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                                   dataLength: bytes) == kCMBlockBufferNoErr else {
            throw MediaEngineError.failed("오디오 말미 버퍼를 만들 수 없습니다.")
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                       presentationTimeStamp: first, decodeTimeStamp: .invalid)
        var size = Int(audio.mBytesPerFrame), sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else {
            throw MediaEngineError.failed("오디오 말미 샘플을 만들 수 없습니다.")
        }
        return sample
    }
    /// Shared by the supervisor and both pumps of one attempt.
    private final class Attempt: @unchecked Sendable {
        private let state = NSLock()
        /// Serialises appends and markAsFinished with cancelWriting, which must not run concurrently.
        private let writerLock = NSLock()
        private var abandonedFlag = false
        private var failureValue: Error?
        private var lastActivity = ProcessInfo.processInfo.systemUptime
        private var frameCount = 0
        var isAbandoned: Bool { state.lock(); defer { state.unlock() }; return abandonedFlag }
        var failure: Error? { state.lock(); defer { state.unlock() }; return failureValue }
        var shouldStop: Bool { state.lock(); defer { state.unlock() }; return abandonedFlag || failureValue != nil }
        var frames: Int { state.lock(); defer { state.unlock() }; return frameCount }
        var idleSeconds: TimeInterval { state.lock(); defer { state.unlock() }; return ProcessInfo.processInfo.systemUptime - lastActivity }
        func abandon() { state.lock(); abandonedFlag = true; state.unlock() }
        func fail(_ error: Error) { state.lock(); if failureValue == nil { failureValue = error }; state.unlock() }
        func touch(frame: Bool) {
            state.lock(); lastActivity = ProcessInfo.processInfo.systemUptime; if frame { frameCount += 1 }; state.unlock()
        }
        /// Runs `body` unless the attempt has been abandoned; an abandoned writer is never touched again.
        func withWriter(_ body: () -> Void) {
            writerLock.lock(); defer { writerLock.unlock() }
            guard !isAbandoned else { return }
            body()
        }
        func cancelWriter(_ writer: AVAssetWriter) {
            writerLock.lock(); defer { writerLock.unlock() }
            if writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
        }
    }
    private enum AttemptOutcome { case completed, stalled }

    /// Forwards only increasing values, so a restarted attempt does not move the bar backwards.
    private final class ProgressGate: @unchecked Sendable {
        private let lock = NSLock()
        private var highest = -1.0
        private let forward: (Double) -> Void
        init(_ forward: @escaping (Double) -> Void) { self.forward = forward }
        func report(_ value: Double) {
            lock.lock(); let isNew = value > highest; if isNew { highest = value }; lock.unlock()
            if isNew { forward(value) }
        }
    }

    private func run(plan: RenderPlan, to destination: URL, progress: @escaping (Double) -> Void) throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        guard destination.isFileURL, destination.pathExtension.lowercased() == codec.fileExtension else { throw MediaEngineError.invalid("선택한 형식의 출력 확장자는 .\(codec.fileExtension)입니다.") }
        guard !fileManager.fileExists(atPath: destination.path) else { throw MediaEngineError.failed("기존 파일은 덮어쓰지 않습니다: \(destination.lastPathComponent)") }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              fileManager.isWritableFile(atPath: directory.path) else { throw MediaEngineError.failed("출력 폴더에 쓸 수 없습니다: \(directory.path)") }
        let resources = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // External ExFAT volumes can report zero for the APFS-specific important-usage key.
        let filesystem = try fileManager.attributesOfFileSystem(forPath: directory.path)
        let filesystemFree = (filesystem[.systemFreeSize] as? NSNumber)?.int64Value
        let importantFree = resources?.volumeAvailableCapacityForImportantUsage
        let availableFree = (importantFree ?? 0) > 0 ? importantFree : filesystemFree
        let estimatedRate = codec == .proRes422 ? max(videoBitRate, Int(plan.videoComposition.renderSize.width * plan.videoComposition.renderSize.height * 4 / plan.frameDuration.seconds)) : videoBitRate
        let estimate = max(Int64(plan.duration.seconds * Double(estimatedRate + 192_000) / 8 * 1.2) + 64 * 1_024 * 1_024, minimumFreeSpaceOverride ?? 0)
        if let available = availableFree, available < estimate {
            throw MediaEngineError.failed("출력 공간이 부족합니다. 최소 예상 필요 공간: \(estimate / 1_048_576)MB, 사용 가능: \(available / 1_048_576)MB")
        }
        if isCancelled { throw MediaEngineError.cancelled }
        // Diagnose the full glyph footprint before raster clipping. Hidden captions are absent
        // from instructions; decorative titles may intentionally extend beyond the canvas.
        var inspected: Set<UUID> = []
        for instruction in plan.videoComposition.instructions {
            guard let instruction = instruction as? TimelineInstruction else { continue }
            for layer in instruction.layers where inspected.insert(layer.clip.id).inserted {
                guard let role = CaptionQuery.role(of: layer.clip), role != .title else { continue }
                if let report = try CaptionReadability.assess(layer.clip, width: Int(plan.videoComposition.renderSize.width), height: Int(plan.videoComposition.renderSize.height)), report.outsideCanvas {
                    throw MediaEngineError.invalid("자막 전체 문구가 화면 밖에서 잘립니다: \(String(layer.clip.title?.text.prefix(24) ?? "")) · 자막 안전 영역 맞춤 또는 분할 후 다시 출력하세요.")
                }
            }
        }
        let gate = ProgressGate(progress)
        gate.report(0)
        var attemptNumber = 1
        while true {
            switch try runAttempt(plan: plan, destination: destination, directory: directory, progress: gate) {
            case .completed:
                gate.report(1)
                return
            case .stalled:
                guard attemptNumber < maximumAttempts else {
                    throw MediaEngineError.failed("출력이 \(Int(stallTimeout.rounded()))초 동안 진행되지 않아 중단했습니다. 처음부터 \(maximumAttempts)번 시도했지만 끝내지 못했습니다. 앱을 다시 실행한 뒤 출력하세요.")
                }
                attemptNumber += 1
                lock.lock(); restarts += 1; let handler = restartHandler; lock.unlock()
                handler?(attemptNumber, maximumAttempts)
            }
        }
    }

    private func runAttempt(plan: RenderPlan, destination: URL, directory: URL, progress gate: ProgressGate) throws -> AttemptOutcome {
        let fileManager = FileManager.default
        if isCancelled { throw MediaEngineError.cancelled }
        // Keep AVAssetWriter's asynchronous .sb-* sidecars inside this attempt's private scratch directory.
        let scratch = directory.appendingPathComponent(".JHCut-export-\(UUID().uuidString).partial", isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        let temporary = scratch.appendingPathComponent("render.partial." + codec.fileExtension)
        let attempt = Attempt()
        // An abandoned attempt removes its scratch itself, after its writer has been cancelled.
        defer { if !attempt.isAbandoned { try? fileManager.removeItem(at: scratch) } }
        let range = CMTimeRange(start: .zero, duration: plan.duration)
        let videoReader = try AVAssetReader(asset: plan.composition)
        videoReader.timeRange = range
        let videoTracks = plan.composition.tracks(withMediaType: .video)
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                            kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
        videoOutput.videoComposition = plan.videoComposition
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else { throw MediaEngineError.failed("영상 합성 디코더를 만들 수 없습니다.") }
        videoReader.add(videoOutput)
        let audioTracks = plan.composition.tracks(withMediaType: .audio)
        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            // A reader of its own: a full audio buffer can never hold back the next video frame.
            let reader = try AVAssetReader(asset: plan.composition)
            reader.timeRange = range
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false])
            output.audioMix = plan.audioMix
            output.audioTimePitchAlgorithm = .spectral
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw MediaEngineError.failed("오디오 믹서 생성에 실패했습니다.") }
            reader.add(output); audioReader = reader; audioOutput = output
        }
        let writer = try AVAssetWriter(outputURL: temporary, fileType: codec == .proRes422 ? .mov : .mp4)
        // AVAssetWriter may stage the whole media payload while putting the movie header first.
        // Give it this attempt's private directory on the output volume for that final pass.
        writer.directoryForTemporaryFiles = scratch
        writer.shouldOptimizeForNetworkUse = true
        let frameRate = 1.0 / plan.frameDuration.seconds
        var videoSettings: [String: Any] = [AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: Int(plan.videoComposition.renderSize.width), AVVideoHeightKey: Int(plan.videoComposition.renderSize.height),
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
        if codec != .proRes422 {
            var compression: [String: Any] = [AVVideoAverageBitRateKey: videoBitRate, AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoMaxKeyFrameIntervalKey: Int(frameRate), AVVideoAllowFrameReorderingKey: false]
            if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        // The default 600 Hz clock rounds NTSC frame boundaries. A request at
        // 30 * 1001/24000 could then decode frame 29 instead of the frozen frame 30.
        videoInput.mediaTimeScale = plan.frameDuration.timescale
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw MediaEngineError.failed("선택한 영상 인코더를 만들 수 없습니다.") }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw MediaEngineError.failed("AAC 인코더를 만들 수 없습니다.") }
            writer.add(input); audioInput = input
        }
        // Nothing has started yet: a failure here cleans up synchronously.
        guard writer.startWriting() else { throw writer.error ?? MediaEngineError.failed("출력 파일 생성에 실패했습니다.") }
        writer.startSession(atSourceTime: .zero)
        guard videoReader.startReading() else {
            writer.cancelWriting(); throw videoReader.error ?? MediaEngineError.failed("미디어 읽기를 시작할 수 없습니다.")
        }
        if let audioReader, !audioReader.startReading() {
            videoReader.cancelReading(); writer.cancelWriting()
            throw audioReader.error ?? MediaEngineError.failed("미디어 읽기를 시작할 수 없습니다.")
        }
        // A 44.1kHz -> 48kHz AVFoundation mixer can finish up to one millisecond
        // before an otherwise exact timeline end. Only compensate that terminal
        // resampling gap when real audio content reaches the requested end.
        let audioReachesEnd = audioTracks.contains { track in
            track.segments.contains { !$0.isEmpty && CMTimeCompare(CMTimeRangeGetEnd($0.timeMapping.target), plan.duration) == 0 }
        }
        let pumps = DispatchGroup()
        pumps.enter()
        DispatchQueue(label: "studio.jhcut.export.video", qos: .userInitiated).async { [self] in
            defer { pumps.leave() }
            var finished = false, lastProgress = -1.0
            while !finished {
                if attempt.shouldStop || isCancelled { break }
                if videoReader.status == .failed { attempt.fail(videoReader.error ?? MediaEngineError.failed("미디어 읽기 오류")); break }
                if writer.status == .failed { attempt.fail(writer.error ?? MediaEngineError.failed("출력 쓰기 오류: 디스크 공간과 권한을 확인하세요.")); break }
                guard videoInput.isReadyForMoreMediaData else { Thread.sleep(forTimeInterval: 0.002); continue }
                // This call can block; the supervisor, not this queue, decides when it has taken too long.
                let next: CMSampleBuffer? = autoreleasepool { videoOutput.copyNextSampleBuffer() }
                var appended = false
                attempt.withWriter {
                    if let next {
                        if videoInput.append(next) { appended = true }
                        else { attempt.fail(writer.error ?? MediaEngineError.failed("영상 프레임 쓰기 실패")) }
                    } else { videoInput.markAsFinished(); finished = true }
                }
                if attempt.isAbandoned { return }
                guard let next, appended else { continue }
                attempt.touch(frame: true)
                let fraction = min(0.99, (CMSampleBufferGetPresentationTimeStamp(next).seconds + plan.frameDuration.seconds) / plan.duration.seconds)
                if fraction - lastProgress >= 0.01 { gate.report(fraction); lastProgress = fraction }
            }
            // Same thread as the reads, and only after the last read has returned.
            if !finished && !attempt.isAbandoned { videoReader.cancelReading() }
        }
        if let audioReader, let audioOutput, let audioInput {
            pumps.enter()
            DispatchQueue(label: "studio.jhcut.export.audio", qos: .userInitiated).async { [self] in
                defer { pumps.leave() }
                var finished = false, continuousAudioPCM = true
                var lastAudioEnd: CMTime?, lastAudioFormat: CMAudioFormatDescription?
                while !finished {
                    if attempt.shouldStop || isCancelled { break }
                    if audioReader.status == .failed { attempt.fail(audioReader.error ?? MediaEngineError.failed("미디어 읽기 오류")); break }
                    if writer.status == .failed { attempt.fail(writer.error ?? MediaEngineError.failed("출력 쓰기 오류: 디스크 공간과 권한을 확인하세요.")); break }
                    guard audioInput.isReadyForMoreMediaData else { Thread.sleep(forTimeInterval: 0.002); continue }
                    let next: CMSampleBuffer? = autoreleasepool { audioOutput.copyNextSampleBuffer() }
                    var tail: CMSampleBuffer?
                    if next == nil, audioReachesEnd, continuousAudioPCM, let end = lastAudioEnd, let format = lastAudioFormat {
                        do { tail = try Self.resamplingTail(from: end, until: plan.duration, format: format) }
                        catch { attempt.fail(error); break }
                    }
                    var appended = false
                    attempt.withWriter {
                        if let next {
                            if audioInput.append(next) { appended = true }
                            else { attempt.fail(writer.error ?? MediaEngineError.failed("오디오 샘플 쓰기 실패")) }
                        } else {
                            if let tail, !audioInput.append(tail) { attempt.fail(writer.error ?? MediaEngineError.failed("오디오 말미 쓰기 실패")); return }
                            audioInput.markAsFinished(); finished = true
                        }
                    }
                    if attempt.isAbandoned { return }
                    guard let next, appended else { continue }
                    attempt.touch(frame: false)
                    let pts = CMSampleBufferGetPresentationTimeStamp(next)
                    if let previous = lastAudioEnd, CMTimeCompare(pts, previous) != 0 { continuousAudioPCM = false }
                    lastAudioEnd = pts + CMTime(value: Int64(CMSampleBufferGetNumSamples(next)), timescale: 48_000)
                    lastAudioFormat = CMSampleBufferGetFormatDescription(next)
                }
                if !finished && !attempt.isAbandoned { audioReader.cancelReading() }
            }
        }
        // The supervisor never waits on AVFoundation: it polls, and gives up on an attempt instead of blocking.
        func abandon() {
            attempt.abandon()
            DispatchQueue.global(qos: .utility).async {
                attempt.cancelWriter(writer)
                try? FileManager.default.removeItem(at: scratch)
            }
        }
        while pumps.wait(timeout: .now() + 0.05) == .timedOut {
            if isCancelled { abandon(); throw MediaEngineError.cancelled }
            if let failure = attempt.failure { abandon(); throw failure }
            if attempt.idleSeconds >= stallTimeout { abandon(); return .stalled }
        }
        // Both pumps have returned, so nothing else touches the writer or the readers now.
        if isCancelled { attempt.cancelWriter(writer); throw MediaEngineError.cancelled }
        if let failure = attempt.failure { attempt.cancelWriter(writer); throw failure }
        guard videoReader.status == .completed, audioReader.map({ $0.status == .completed }) ?? true else {
            attempt.cancelWriter(writer)
            throw videoReader.error ?? audioReader?.error ?? MediaEngineError.failed("모든 미디어 샘플을 읽지 못했습니다.")
        }
        let expectedFrames = Int(ceil(plan.duration.seconds / plan.frameDuration.seconds - 0.000_001))
        guard attempt.frames == expectedFrames else {
            attempt.cancelWriter(writer)
            throw MediaEngineError.failed("프레임 수가 예상과 다릅니다: \(attempt.frames) / \(expectedFrames)")
        }
        writer.endSession(atSourceTime: plan.duration)
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        let finishing = ProcessInfo.processInfo.systemUptime
        while finished.wait(timeout: .now() + 0.05) == .timedOut {
            if isCancelled { abandon(); throw MediaEngineError.cancelled }
            if ProcessInfo.processInfo.systemUptime - finishing >= stallTimeout { abandon(); return .stalled }
        }
        if isCancelled { throw MediaEngineError.cancelled }
        guard writer.status == .completed else { throw writer.error ?? MediaEngineError.failed("MP4 마무리에 실패했습니다.") }
        // The private scratch directory is on the destination volume, so this final rename is atomic.
        // Exclusive publication also rejects destinations created during encoding; ExFAT uses exclusive copy.
        try ExclusivePublication.file(from: temporary, to: destination) { if self.isCancelled { throw MediaEngineError.cancelled } }
        return .completed
    }
}
