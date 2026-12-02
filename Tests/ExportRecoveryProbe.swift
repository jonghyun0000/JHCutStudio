// Export stall recovery and Cancel. Compile with App/EditorModel.swift, App/EditorProductivity.swift,
// App/EditorWorkflow.swift, App/EditorQuality.swift, Validation/Fixtures.swift and Validation/MediaInspection.swift.
//
// The real failure (production-scenarios, 2026-11-06): a 180-second real-footage export stopped at 73.6%
// for 30 minutes. The crash report showed the export thread blocked in copyNextSampleBuffer, waiting for
// a video frame that never came. The old watchdog and Cancel ran on that same thread, so neither fired.
// StallingCompositor reproduces that condition on demand: it keeps a composition request and never
// finishes it, so the reader's next video frame never arrives and copyNextSampleBuffer blocks.
import Foundation
import AppKit
import AVFoundation
import CoreImage
@testable import JHCutCore

final class StallingCompositor: NSObject, AVVideoCompositing {
    enum Mode { case off, once, always }
    private static let lock = NSLock()
    private static var mode = Mode.off
    private static var stallSeconds = 0.0
    private static var held: [AVAsynchronousVideoCompositionRequest] = []
    private static var heldTotal = 0
    private let inner = TimelineCompositor()
    static func arm(_ value: Mode, at seconds: Double) { lock.lock(); mode = value; stallSeconds = seconds; lock.unlock() }
    static var heldCount: Int { lock.lock(); defer { lock.unlock() }; return heldTotal }
    /// Finishes held requests with an error so the blocked reads of abandoned attempts can unwind.
    static func releaseAll() {
        lock.lock(); let requests = held; held = []; lock.unlock()
        for request in requests { request.finish(with: NSError(domain: "ExportRecoveryProbe", code: 1)) }
    }
    var sourcePixelBufferAttributes: [String: any Sendable]? { inner.sourcePixelBufferAttributes }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { inner.requiredPixelBufferAttributesForRenderContext }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) { inner.renderContextChanged(newRenderContext) }
    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        Self.lock.lock()
        let late = request.compositionTime.seconds >= Self.stallSeconds - 0.000_001
        let hold: Bool
        switch Self.mode {
        case .off: hold = false
        case .once: hold = late; if hold { Self.mode = .off }
        case .always: hold = late
        }
        if hold { Self.held.append(request); Self.heldTotal += 1 }
        Self.lock.unlock()
        if !hold { inner.startRequest(request) }
    }
    func cancelAllPendingVideoCompositionRequests() { inner.cancelAllPendingVideoCompositionRequests() }
}

private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    func add(_ value: Value) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return storage }
}

@main struct ExportRecoveryProbe {
    @MainActor static func main() async {
        setbuf(stdout, nil); _ = NSApplication.shared
        // A broken fix would hang this probe the way the export hung; fail loudly instead.
        DispatchQueue.global().asyncAfter(deadline: .now() + 600) {
            print("FAIL Probe watchdog: an export did not return within 600 seconds"); exit(2)
        }
        do { try await run() }
        catch { print("FAIL Export recovery probe stopped: \(error)"); exit(1) }
    }

    @MainActor static func run() async throws {
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/ExportRecovery")
        let fm = FileManager.default
        var rows: [[String: Any]] = []
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)")
        }
        defer {
            try? JSONSerialization.data(withJSONObject: ["checks": rows, "scope": "ExportJob and EditorModel export queue with a compositor that withholds a frame. Reproduces the observed blocked read; not a reproduction of the original AVFoundation-internal cause."], options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true); return url
        }
        func scratch(in directory: URL) -> [String] {
            let names = (try? fm.subpathsOfDirectory(atPath: directory.path)) ?? []
            return names.filter { $0.split(separator: "/").contains { $0.hasPrefix(".JHCut-export-") } }
        }
        /// The abandoned writer is cancelled on another queue, so its scratch disappears shortly after.
        func scratchAfterCleanup(in directory: URL) async -> [String] {
            let deadline = now() + 10
            while now() < deadline, !scratch(in: directory).isEmpty { try? await Task.sleep(nanoseconds: 50_000_000) }
            return scratch(in: directory)
        }
        func isCancellation(_ error: Error?) -> Bool {
            if case MediaEngineError.cancelled? = error as? MediaEngineError { return true }
            return error is CancellationError
        }
        /// Decoded frames for a direct picture comparison between two outputs.
        func frames(_ url: URL, _ indices: Set<Int>) throws -> [Int: CGImage] {
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else { throw ProjectError("No video track in \(url.lastPathComponent)") }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output); guard reader.startReading() else { throw reader.error ?? ProjectError("Decode failed") }
            let context = CIContext(options: [.cacheIntermediates: false])
            var result: [Int: CGImage] = [:], index = 0
            while let sample = output.copyNextSampleBuffer() {
                if indices.contains(index), let buffer = CMSampleBufferGetImageBuffer(sample) {
                    let image = CIImage(cvPixelBuffer: buffer)
                    result[index] = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                }
                index += 1
            }
            return result
        }
        /// Pixels whose channels differ by more than 32 levels. The fixture's frame counter and moving
        /// marker make neighbouring frames differ by thousands of pixels at this canvas size.
        func changedPixels(_ lhs: CGImage, _ rhs: CGImage) throws -> Int {
            let a = try MediaInspection.rgba(lhs), b = try MediaInspection.rgba(rhs)
            guard a.count == b.count else { return Int.max }
            var changed = 0
            for offset in stride(from: 0, to: a.count, by: 4) where (0..<3).contains(where: { abs(Int(a[offset + $0]) - Int(b[offset + $0])) > 32 }) { changed += 1 }
            return changed
        }

        let fixtures = try await Fixtures.generate(in: try folder("fixtures"))
        let video = try await MediaImporter.inspect(url: fixtures.videos[0])
        let tone = try await MediaImporter.inspect(url: fixtures.bgm)
        var project = Project(name: "Export recovery")
        project.assets = [video, tone]
        project.sequence.tracks[0].clips = [Clip(name: "Picture", assetID: video.id, duration: MediaTime(seconds: 4))]
        project.sequence.tracks[3].clips = [Clip(name: "Tone", assetID: tone.id, duration: MediaTime(seconds: 4), volume: 0.5)]
        let expectedFrames = 120, expectedAudio = 4 * 48_000
        func plan(_ compositor: AVVideoCompositing.Type) async throws -> RenderPlan {
            let built = try await TimelineRenderer.build(project: project)
            built.videoComposition.customVideoCompositorClass = compositor
            return built
        }
        func exact(_ movie: DecodedMovie) -> Bool {
            movie.frameCount == expectedFrames && movie.monotonic && abs(movie.videoEndSeconds - 4) < 0.001
                && Int(movie.metrics["audioDecodedSamplesPerChannel"] ?? 0) == expectedAudio
        }
        func describe(_ movie: DecodedMovie) -> String {
            "\(movie.frameCount) frames, end \(movie.videoEndSeconds)s, audio \(Int(movie.metrics["audioDecodedSamplesPerChannel"] ?? 0)) samples/channel"
        }

        // 1. Normal export through the new two-reader path.
        let baseDirectory = try folder("baseline"), baseURL = baseDirectory.appendingPathComponent("baseline.mp4")
        let baseJob = ExportJob(stallTimeout: 2, maximumAttempts: 3)
        var started = now()
        try await baseJob.export(plan: try await plan(TimelineCompositor.self), to: baseURL) { _ in }
        let baseSeconds = now() - started
        let base = try await MediaInspection.decode(baseURL)
        check("Normal export keeps exact frames, end time and audio samples", exact(base) && baseJob.restartCount == 0, describe(base) + String(format: ", %.2fs", baseSeconds))
        // Check top-level ISO boxes: the small generated fixture uses 32-bit box sizes.
        // A local-only writer can produce a decodable movie with its index after the media.
        let movieBytes = try Data(contentsOf: baseURL)
        var offset = 0
        var firstMovieBox: String?
        while offset + 8 <= movieBytes.count {
            let length = movieBytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(decoding: movieBytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if type == "moov" || type == "mdat" { firstMovieBox = type; break }
            guard length >= 8, length <= movieBytes.count - offset else { break }
            offset += length
        }
        check("MP4 index precedes media so playback can begin during download", firstMovieBox == "moov")
        check("Normal export leaves no scratch folder", scratch(in: baseDirectory).isEmpty)

        // 2. One frame never arrives: the attempt is abandoned and the export restarts from the beginning.
        let onceDirectory = try folder("stall-once"), onceURL = onceDirectory.appendingPathComponent("restarted.mp4")
        let onceJob = ExportJob(stallTimeout: 2, maximumAttempts: 3)
        let onceRestarts = Recorder<[Int]>(), onceProgress = Recorder<Double>()
        onceJob.onRestart = { attempt, total in onceRestarts.add([attempt, total]) }
        StallingCompositor.arm(.once, at: 1.5)
        let heldBeforeOnce = StallingCompositor.heldCount
        started = now()
        var onceError: Error?
        do { try await onceJob.export(plan: try await plan(StallingCompositor.self), to: onceURL) { onceProgress.add($0) } }
        catch { onceError = error }
        let onceSeconds = now() - started
        check("A frame that never arrives is detected and the export restarts once",
              onceError == nil && StallingCompositor.heldCount - heldBeforeOnce == 1 && onceJob.restartCount == 1 && onceRestarts.values == [[2, 3]],
              "error \(onceError?.localizedDescription ?? "none"), held \(StallingCompositor.heldCount - heldBeforeOnce), restarts \(onceRestarts.values)")
        let once = onceError == nil ? try await MediaInspection.decode(onceURL) : DecodedMovie()
        check("The restarted export is complete: exact frames, end time and audio samples", exact(once), describe(once))
        let comparedIndices: Set<Int> = [0, 44, 45, 46, 90, 119]
        let baseFrames = try frames(baseURL, comparedIndices)
        let onceFrames = onceError == nil ? try frames(onceURL, comparedIndices) : [:]
        let differences = try comparedIndices.sorted().map { index -> Int in
            guard let a = baseFrames[index], let b = onceFrames[index] else { return Int.max }
            return try changedPixels(a, b)
        }
        let neighbour = try changedPixels(baseFrames[44]!, baseFrames[46]!)
        check("Restarted output shows the same pictures as the normal export, including the stalled frame",
              differences.allSatisfy { $0 < 200 } && neighbour > 1_000,
              "changed pixels at frames \(comparedIndices.sorted()): \(differences); frames 44 vs 46 of one output: \(neighbour)")
        let progress = onceProgress.values
        check("Progress never moves backwards across the restart", zip(progress, progress.dropFirst()).allSatisfy { $0 < $1 } && progress.last == 1,
              "\(progress.count) updates, last \(progress.last ?? -1)")
        check("Recovery costs about one stall timeout", onceSeconds < 2 + 3 * baseSeconds + 6, String(format: "%.2fs with a 2s stall timeout; normal export %.2fs", onceSeconds, baseSeconds))
        let onceLeft = await scratchAfterCleanup(in: onceDirectory)
        check("The abandoned attempt removes its scratch folder", onceLeft.isEmpty, onceLeft.joined(separator: ", "))

        // 3. Cancel while blocked. The default 60-second timeout means only Cancel can end it in time.
        let cancelDirectory = try folder("cancel-while-blocked"), cancelURL = cancelDirectory.appendingPathComponent("cancelled.mp4")
        let cancelJob = ExportJob()
        StallingCompositor.arm(.always, at: 1.0)
        let heldBeforeCancel = StallingCompositor.heldCount
        let cancelPlan = try await plan(StallingCompositor.self)
        let cancelTask = Task.detached { () -> Error? in
            do { try await cancelJob.export(plan: cancelPlan, to: cancelURL) { _ in }; return nil } catch { return error }
        }
        var deadline = now() + 60
        while StallingCompositor.heldCount == heldBeforeCancel && now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let blocked = StallingCompositor.heldCount > heldBeforeCancel
        try await Task.sleep(nanoseconds: 500_000_000)
        started = now(); cancelJob.cancel()
        let cancelError = await cancelTask.value
        let cancelSeconds = now() - started
        check("Cancel takes effect while the export is blocked waiting for a frame",
              blocked && isCancellation(cancelError) && cancelSeconds < 1.0,
              String(format: "blocked %@, returned %.3fs after Cancel, error %@", blocked ? "yes" : "no", cancelSeconds, cancelError?.localizedDescription ?? "none"))
        let cancelLeft = await scratchAfterCleanup(in: cancelDirectory)
        check("Cancelled export publishes nothing and removes its scratch folder", !fm.fileExists(atPath: cancelURL.path) && cancelLeft.isEmpty, cancelLeft.joined(separator: ", "))

        // 4. Every attempt stalls: a clear failure after the allowed attempts, never a hang.
        let failDirectory = try folder("stall-every-attempt"), failURL = failDirectory.appendingPathComponent("never.mp4")
        let failJob = ExportJob(stallTimeout: 1.5, maximumAttempts: 2)
        let failRestarts = Recorder<[Int]>()
        failJob.onRestart = { attempt, total in failRestarts.add([attempt, total]) }
        StallingCompositor.arm(.always, at: 1.0)
        started = now()
        var failError: Error?
        do { try await failJob.export(plan: try await plan(StallingCompositor.self), to: failURL) { _ in } } catch { failError = error }
        let failSeconds = now() - started
        let failMessage = failError?.localizedDescription ?? ""
        check("A stall on every attempt ends in a clear failure instead of a hang",
              failMessage.contains("진행되지 않아") && failMessage.contains("2번") && !isCancellation(failError) && failJob.restartCount == 1 && failRestarts.values == [[2, 2]] && failSeconds < 2 * (1.5 + 3 * baseSeconds) + 8,
              String(format: "%.2fs, restarts %@, message %@", failSeconds, "\(failRestarts.values)", failMessage))
        let failLeft = await scratchAfterCleanup(in: failDirectory)
        check("Failed export publishes nothing and removes its scratch folders", !fm.fileExists(atPath: failURL.path) && failLeft.isEmpty, failLeft.joined(separator: ", "))

        // 5. The editor's export queue: the UI must leave “Exporting” promptly when Cancel is pressed.
        TimelineRenderer.compositorOverride = StallingCompositor.self
        defer { TimelineRenderer.compositorOverride = nil }
        func model(_ name: String) throws -> EditorModel {
            let directory = try folder(name)
            let editor = EditorModel(recoveryStore: RecoveryStore(directory: directory.appendingPathComponent("Recovery")), exportHistoryURL: directory.appendingPathComponent("journal.json"))
            editor.reportsDirectory = directory.appendingPathComponent("Reports"); editor.exportSidecarSRT = false
            return editor
        }
        func request(_ name: String, in directory: String) -> QueuedExport {
            QueuedExport(project: project, baseURL: nil, url: root.appendingPathComponent(directory).appendingPathComponent(name + ".mp4"), codec: .h264, bitRate: 4_000_000, sidecarSRT: false)
        }
        let app = try model("app-cancel")
        StallingCompositor.arm(.always, at: 1.0)
        let heldBeforeApp = StallingCompositor.heldCount
        let blockedRequest = request("blocked", in: "app-cancel")
        app.exportQueue = [blockedRequest]; app.startNextExport()
        deadline = now() + 60
        while StallingCompositor.heldCount == heldBeforeApp && now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let appBlocked = StallingCompositor.heldCount > heldBeforeApp && app.isExporting
        try await Task.sleep(nanoseconds: 500_000_000)
        started = now(); app.cancelExport()
        deadline = now() + 30
        while app.isExporting && now() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let appCancelSeconds = now() - started
        check("Editor leaves Exporting within a second when Cancel is pressed during a blocked export",
              appBlocked && !app.isExporting && appCancelSeconds < 1.0 && app.exportQueue.first?.status == "취소" && app.error == nil,
              String(format: "blocked %@, %.3fs, status %@", appBlocked ? "yes" : "no", appCancelSeconds, app.exportQueue.first?.status ?? "none"))
        check("Editor publishes no movie for the cancelled request", !fm.fileExists(atPath: blockedRequest.url.path))
        StallingCompositor.arm(.off, at: 0)
        let nextRequest = request("blocked", in: "app-cancel")
        try app.enqueueExport(nextRequest)
        deadline = now() + 120
        while app.isExporting && now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let after = fm.fileExists(atPath: nextRequest.url.path) ? try await MediaInspection.decode(nextRequest.url) : DecodedMovie()
        check("The same editor exports the cancelled filename after stopping the blocked render", app.exportQueue.last?.status == "완료" && exact(after),
              "\(app.exportQueue.last?.status ?? "none"); " + describe(after))

        // 6. The editor with the default 60-second timeout: one stall, the notice, then a complete movie.
        let restarted = try model("app-restart")
        StallingCompositor.arm(.once, at: 1.5)
        let restartRequest = request("restarted", in: "app-restart")
        restarted.exportQueue = [restartRequest]; restarted.startNextExport()
        var notice: String?
        started = now(); deadline = now() + 180
        while restarted.isExporting && now() < deadline {
            if notice == nil, let note = restarted.exportRestartNote { notice = note }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let restartSeconds = now() - started
        let restartedMovie = fm.fileExists(atPath: restartRequest.url.path) ? try await MediaInspection.decode(restartRequest.url) : DecodedMovie()
        check("Editor shows the restart notice during recovery and clears it afterwards",
              notice == UIL10n.format("ui.export.restarting", 2, 3) && restarted.exportRestartNote == nil, "notice \(notice ?? "none")")
        check("Editor's recovered export is complete and marked done",
              restarted.exportQueue.first?.status == "완료" && exact(restartedMovie) && restartSeconds > 59 && restartSeconds < 60 + 6 * baseSeconds + 20,
              String(format: "%@ in %.1fs; ", restarted.exportQueue.first?.status ?? "none", restartSeconds) + describe(restartedMovie))

        // Abandoned attempts can unwind once their frames are released; the process must stay healthy.
        StallingCompositor.releaseAll()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        TimelineRenderer.compositorOverride = nil
        let finalURL = try folder("after-release").appendingPathComponent("final.mp4")
        try await ExportJob().export(plan: try await plan(TimelineCompositor.self), to: finalURL) { _ in }
        let final = try await MediaInspection.decode(finalURL)
        check("Released abandoned attempts unwind and a later normal export is exact", exact(final), describe(final))

        let failed = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("EXPORT_RECOVERY_RESULT checks=\(rows.count) failures=\(failed)")
        if failed > 0 { exit(1) }
    }
}
