import Foundation
import JHCutCore

// MARK: - Person cut-out (U11, 2026-11-01)

extension EditorModel {
    /// A video clip on a picture track whose background can be removed.
    var personCutoutSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, track.kind == .video || track.kind == .overlay, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.supported, asset.kind == .video else { return nil }
        return (track, clip, asset)
    }

    var personCutoutProblem: String? {
        guard let (track, clip, _) = personCutoutSelection else { return UIL10n.text("영상 클립을 선택하세요.") }
        guard !track.isLocked else { return UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요.") }
        guard clip.sourceDuration.seconds <= PersonCutoutRenderer.maximumSeconds else { return UIL10n.text("인물 배경 제거는 한 번에 5분까지 합니다. 클립을 나눈 뒤 실행하세요.") }
        return nil
    }

    /// Makes a copy of the clip with only the people kept (transparent elsewhere) and switches the clip to it in one Undo
    /// step. Whatever is on a lower track shows through. The source file is never changed.
    func cutOutPerson(quality: PersonMatteQuality) {
        guard !busyDocument else { return }
        if let problem = personCutoutProblem { error = problem; return }
        guard let (track, clip, asset) = personCutoutSelection else { return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), snapshot = project, folder = generatedMediaRoot, matte = personMatteOverride ?? .vision(quality)
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.cutout.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            let destination = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-cutout-" + UUID().uuidString + ".mov")
            var applied = false
            defer { if !applied { GeneratedMediaRegistry.discard(destination) } }
            do {
                try validateAsyncJob(ticket)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let identity = try await EditorSourceIdentity.capture(url)
                let report = try await PersonCutoutRenderer.process(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration, destination: destination, matte: matte) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.cutout.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                let record = try await GeneratedMediaRegistry.register(file: destination, purpose: .personCutout, projectID: snapshot.id, jobID: ticket.id,
                                                                       sourceName: asset.name, sourceSHA256: asset.contentHash,
                                                                       sourceStart: clip.sourceStart.seconds, sourceDuration: clip.sourceDuration.seconds)
                var cut = try await MediaImporter.inspect(url: destination)
                guard cut.supported else { throw ProjectError(cut.issue ?? UIL10n.text("배경을 제거한 사본을 읽지 못했습니다.")) }
                cut.name = asset.name + " · 배경 제거"; cut.contentHash = record.sha256
                try await checkpointAsyncJob(ticket, "cutout.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project == snapshot else { throw ProjectError(UIL10n.text("작업 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                // The copy keeps the source's timeline, so the clip keeps its own source times.
                var value = clip; value.assetID = cut.id
                guard perform(.batch([.addAsset(cut), .updateClip(trackID: track.id, clip: value)])) else { return }
                applied = true
                let share = Int((Double(report.framesWithPerson) / Double(max(1, report.frames)) * 100).rounded())
                message = UIL10n.format("ui.cutout.done", share)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled || error is CancellationError { message = UIL10n.text("인물 배경 제거 취소됨 · 프로젝트와 파일은 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("인물 배경 제거 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }
}
