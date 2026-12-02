import Foundation
import AVFoundation
import CoreImage
import Vision

// MARK: - Person cut-out (U11, 2026-11-01)
//
// Removes the background around people in a clip's source range and writes a copy with transparency (HEVC with alpha).
// Apple's on-device person segmentation gives a matte for each frame (the same request object is reused so it can use the
// previous frames); separate regions much smaller than the main subject are dropped; the matte is rotated back to the stored picture and upsampled along the picture's own edges. The copy
// keeps the source's stored size, rotation, frame times and timeline (fully transparent before the range) and its sound, so a
// clip can switch to it without changing its source times, and speed, privacy masks and stabilization data keep their meaning.
// Nothing is uploaded and the source is never changed.

public enum PersonMatteQuality: String, CaseIterable, Sendable {
    /// `accurate` matte: 1512×2016, crisper hair and shoulder edges, about 20 fps on 1080p (M4, 2026-11-01). `balanced`: 384×512, about 36 fps.
    case balanced, accurate
    var vision: VNGeneratePersonSegmentationRequest.QualityLevel { self == .accurate ? .accurate : .balanced }
}

public enum PersonMatteSource: Sendable {
    case vision(PersonMatteQuality)
    /// A matte supplied by the caller (tests): upright picture in, greyscale matte of the same size out; nil = nobody.
    case custom(@Sendable (CIImage, CMTime) -> CIImage?)
}

public struct PersonCutoutReport: Equatable, Sendable {
    public let frames: Int
    /// Frames in which at least 0.2 % of the picture was kept.
    public let framesWithPerson: Int
    /// Mean share of the picture kept in those frames (0…1).
    public let meanCoverage: Double
    public let seconds: Double
}

public enum PersonCutoutRenderer {
    public static let maximumSeconds = 5 * 60.0

    /// Whether a file's picture has transparency; re-encoding it to H.264 would flatten it onto black.
    public static func hasAlpha(_ url: URL) async -> Bool {
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let formats = try? await track.load(.formatDescriptions) else { return false }
        return formats.contains { (CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool) == true }
    }

    /// EXIF-style orientation that displays a stored picture upright, from its track transform.
    static func orientation(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        if t.a == 0 && t.b == 1 && t.c == -1 && t.d == 0 { return .right }
        if t.a == 0 && t.b == -1 && t.c == 1 && t.d == 0 { return .left }
        if t.a == -1 && t.d == -1 && t.b == 0 && t.c == 0 { return .down }
        return .up
    }
    /// The orientation that turns an upright picture back into the stored one.
    static func inverse(_ o: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        switch o { case .right: return .left; case .left: return .right; default: return o }
    }

    /// Writes the cut-out of the range to `destination` (a .mov on the source's timeline). Throws if nobody is found anywhere,
    /// so nothing useless is applied. Cancellation leaves no file behind.
    public static func process(url: URL, sourceStart: MediaTime, duration: MediaTime, destination: URL, matte: PersonMatteSource = .vision(.accurate),
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> PersonCutoutReport {
        guard url.isFileURL, sourceStart >= .zero, duration > .zero else { throw MediaEngineError.invalid("인물 배경 제거 구간을 확인하세요.") }
        guard duration.seconds <= maximumSeconds else { throw MediaEngineError.invalid("인물 배경 제거는 한 번에 5분까지 합니다. 클립을 나눈 뒤 실행하세요.") }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw MediaEngineError.failed("기존 파일을 보호하기 위해 새 이름을 선택하세요.") }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaEngineError.invalid("영상이 있는 클립만 배경을 제거할 수 있습니다.") }
        let (natural, transform, nominalRate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let width = Int(natural.width.rounded()), height = Int(natural.height.rounded())
        guard width > 1, height > 1 else { throw MediaEngineError.invalid("영상 크기를 읽지 못했습니다.") }
        let upright = orientation(transform), back = inverse(upright)

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("JHCutCutout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let picture = work.appendingPathComponent("picture.mov")

        // Source frames as 8-bit Rec. 709, the space the timeline works in.
        let colour: [String: Any] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: sourceStart.cmTime, duration: duration.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, AVVideoColorPropertiesKey: colour])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaEngineError.failed("영상을 읽지 못했습니다.") }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: picture, fileType: .mov)
        let rate = Double(nominalRate > 0 ? nominalRate : 30)
        let bitRate = max(8_000_000, Int(Double(width * height) * rate * 0.1))
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoColorPropertiesKey: colour,
                                                                          AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate]])
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        guard writer.canAdd(input) else { throw MediaEngineError.unsupported("이 Mac에서는 투명 영상을 만들 수 없습니다.") }
        writer.add(input)
        guard reader.startReading() else { throw reader.error ?? MediaEngineError.failed("영상을 읽지 못했습니다.") }
        guard writer.startWriting() else { throw writer.error ?? MediaEngineError.failed("사본을 만들지 못했습니다.") }
        writer.startSession(atSourceTime: .zero)

        // Gamma-encoded values pass straight through: no colour conversion happens here.
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
        let request = VNGeneratePersonSegmentationRequest()
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        if case .vision(let quality) = matte { request.qualityLevel = quality.vision }
        let sequence = VNSequenceRequestHandler()
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let clear = CIImage(color: .clear).cropped(to: extent)

        func nextBuffer() throws -> CVPixelBuffer {
            guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? MediaEngineError.failed("사본을 만들지 못했습니다.") }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw MediaEngineError.failed("사본을 만들지 못했습니다.") }
            return buffer
        }
        func append(_ buffer: CVPixelBuffer, at time: CMTime) async throws {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if writer.status == .failed { throw writer.error ?? MediaEngineError.failed("사본을 만들지 못했습니다.") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? MediaEngineError.failed("사본을 만들지 못했습니다.") }
        }
        var frames = 0, withPerson = 0, coverageSum = 0.0
        var wroteFirst = false
        /// One source frame made into its cut-out, or nil at the end of the range.
        func nextFrame() throws -> (buffer: CVPixelBuffer, time: CMTime, coverage: Double)? {
            while let sample = output.copyNextSampleBuffer() {
                guard let source = CMSampleBufferGetImageBuffer(sample) else { continue }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                var mask: CIImage?
                switch matte {
                case .vision:
                    try sequence.perform([request], on: source, orientation: upright)
                    if let result = request.results?.first?.pixelBuffer {
                        // The matte comes back upright whatever the stored rotation is.
                        mask = CIImage(cvPixelBuffer: try removingSmallRegions(result), options: [.colorSpace: NSNull()]).oriented(back)
                    }
                case .custom(let make):
                    if let image = make(CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()]).oriented(upright), time) { mask = image.oriented(back) }
                }
                let picture = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
                let target = try nextBuffer()
                var coverage = 0.0
                if let mask {
                    var moved = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                    // Faint haze at the bottom of the matte's range would let the old background show through.
                    moved = moved.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 1 / 0.9, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: -0.05 / 0.9, y: 0, z: 0, w: 0)])
                        .applyingFilter("CIColorClamp").cropped(to: moved.extent)
                    coverage = meanValue(moved, context: context)
                    let refined: CIImage
                    if moved.extent.width < CGFloat(width) && moved.extent.height < CGFloat(height) {
                        // Follow the picture's own edges when enlarging the matte.
                        refined = picture.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: ["inputSmallImage": moved, "inputSpatialSigma": 3, "inputLumaSigma": 0.15]).cropped(to: extent)
                    } else {
                        refined = moved.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / moved.extent.width, y: CGFloat(height) / moved.extent.height)).cropped(to: extent)
                    }
                    let cut = picture.applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: refined])
                    context.render(cut, to: target, bounds: extent, colorSpace: nil)
                } else {
                    context.render(clear, to: target, bounds: extent, colorSpace: nil)
                }
                return (target, time, coverage)
            }
            return nil
        }
        do {
            while true {
                try Task.checkCancellation()
                guard let frame = try autoreleasepool(invoking: nextFrame) else { break }
                // Before the range the copy is fully transparent, so a later trim cannot reach a hole in the file.
                if !wroteFirst {
                    if frame.time > .zero {
                        let empty = try nextBuffer()
                        context.render(clear, to: empty, bounds: extent, colorSpace: nil)
                        try await append(empty, at: .zero)
                    }
                    wroteFirst = true
                }
                try await append(frame.buffer, at: frame.time)
                frames += 1
                if frame.coverage >= 0.002 { withPerson += 1; coverageSum += frame.coverage }
                let done = frame.time.seconds - sourceStart.seconds
                progress?(min(0.97, 0.97 * done / max(0.001, duration.seconds)))
            }
            if reader.status == .failed { throw reader.error ?? MediaEngineError.failed("영상을 읽지 못했습니다.") }
            guard frames > 0 else { throw MediaEngineError.failed("이 구간에서 영상 프레임을 읽지 못했습니다.") }
            guard withPerson > 0 else { throw MediaEngineError.failed("이 구간에서 사람을 찾지 못했습니다.") }
        } catch {
            reader.cancelReading(); writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        // 20 ms past the range: clip times are stored in 1/60000 s and may end just after the last frame's time.
        let end = (sourceStart + duration).cmTime + CMTime(value: 20, timescale: 1000)
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MediaEngineError.failed("사본을 만들지 못했습니다.") }
        try Task.checkCancellation()

        // The picture plus the source's own sound for the range, on the same timeline.
        let composition = AVMutableComposition()
        let pictureAsset = AVURLAsset(url: picture)
        let pictureRange = CMTimeRange(start: .zero, duration: try await pictureAsset.load(.duration))
        guard let cutTrack = try await pictureAsset.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MediaEngineError.failed("사본을 만들지 못했습니다.") }
        try videoTrack.insertTimeRange(pictureRange, of: cutTrack, at: .zero)
        videoTrack.preferredTransform = transform
        if let sound = try await asset.loadTracks(withMediaType: .audio).first, let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let soundRange = try await sound.load(.timeRange)
            let wanted = CMTimeRange(start: sourceStart.cmTime, duration: duration.cmTime).intersection(soundRange)
            if wanted.duration > .zero {
                if wanted.start > .zero { audioTrack.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: wanted.start)) }
                try audioTrack.insertTimeRange(wanted, of: sound, at: wanted.start)
            }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw MediaEngineError.failed("사본을 저장하지 못했습니다.") }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".jhcut-cutout-\(UUID().uuidString).mov")
        export.outputURL = staging; export.outputFileType = .mov
        await export.export()
        guard export.status == .completed else { try? FileManager.default.removeItem(at: staging); throw export.error ?? MediaEngineError.failed("사본을 저장하지 못했습니다.") }
        do { try FileManager.default.moveItem(at: staging, to: destination) } catch { try? FileManager.default.removeItem(at: staging); throw error }
        withExtendedLifetime((asset, pictureAsset)) {}
        progress?(1)
        return PersonCutoutReport(frames: frames, framesWithPerson: withPerson, meanCoverage: withPerson == 0 ? 0 : coverageSum / Double(withPerson), seconds: duration.seconds)
    }

    /// Share of the largest kept region below which a separate region is dropped. The segmenter sometimes marks a round
    /// sign or lamp as a person (seen on real footage, 2026-11-01); a person far smaller than the main subject goes too.
    public static let smallestRegionShare = 0.15

    /// A copy of the matte without separate regions much smaller than the largest one (labelled on a coarse grid).
    static func removingSmallRegions(_ mask: CVPixelBuffer) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(mask), height = CVPixelBufferGetHeight(mask)
        var copy: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary, &copy) == kCVReturnSuccess, let copy else { throw MediaEngineError.failed("사람 영역을 처리하지 못했습니다.") }
        CVPixelBufferLockBaseAddress(mask, .readOnly); CVPixelBufferLockBaseAddress(copy, [])
        defer { CVPixelBufferUnlockBaseAddress(copy, []); CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let from = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: UInt8.self), let to = CVPixelBufferGetBaseAddress(copy)?.assumingMemoryBound(to: UInt8.self) else { throw MediaEngineError.failed("사람 영역을 처리하지 못했습니다.") }
        let fromRow = CVPixelBufferGetBytesPerRow(mask), toRow = CVPixelBufferGetBytesPerRow(copy)
        for y in 0..<height { memcpy(to + y * toRow, from + y * fromRow, width) }
        let step = max(1, max(width, height) / 512), columns = width / step + 1, rows = height / step + 1
        var label = [Int32](repeating: 0, count: columns * rows)
        var areas: [Int] = [0]
        var stack: [Int32] = []
        func on(_ c: Int) -> Bool {
            let x = min(width - 1, (c % columns) * step), y = min(height - 1, (c / columns) * step)
            return from[y * fromRow + x] >= 16
        }
        for start in 0..<label.count where label[start] == 0 && on(start) {
            let id = Int32(areas.count)
            var area = 0
            label[start] = id; stack.append(Int32(start))
            while let top = stack.popLast() {
                let c = Int(top), x = c % columns, y = c / columns
                area += 1
                for ny in max(0, y - 1)...min(rows - 1, y + 1) {
                    for nx in max(0, x - 1)...min(columns - 1, x + 1) {
                        let n = ny * columns + nx
                        if label[n] == 0 && on(n) { label[n] = id; stack.append(Int32(n)) }
                    }
                }
            }
            areas.append(area)
        }
        guard let largest = areas.max(), largest > 0 else { return copy }
        let limit = Int(Double(largest) * smallestRegionShare)
        guard areas.dropFirst().contains(where: { $0 < limit }) else { return copy }
        // Clear each dropped cell and its neighbours, except cells of a kept region: labels only sample the matte.
        for row in 0..<rows {
            for column in 0..<columns {
                let id = Int(label[row * columns + column])
                guard id > 0, areas[id] < limit else { continue }
                for r in max(0, row - 1)...min(rows - 1, row + 1) {
                    for c in max(0, column - 1)...min(columns - 1, column + 1) {
                        let other = Int(label[r * columns + c])
                        if other > 0 && areas[other] >= limit { continue }
                        for y in (r * step)..<min(height, (r + 1) * step) where c * step < width { memset(to + y * toRow + c * step, 0, min(step, width - c * step)) }
                    }
                }
            }
        }
        return copy
    }

    /// Mean of the red channel, 0…1.
    private static func meanValue(_ image: CIImage, context: CIContext) -> Double {
        guard let average = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent)])?.outputImage else { return 0 }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return Double(pixel[0]) / 255
    }
}
