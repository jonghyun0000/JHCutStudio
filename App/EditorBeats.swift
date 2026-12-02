import Foundation
import JHCutCore

// MARK: - Beat detection (U8, 2026-10-31)

extension EditorModel {
    var beatSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, let id = clip.assetID, let asset = project.assets.first(where: { $0.id == id }),
              asset.supported, asset.kind == .audio || asset.hasAudio else { return nil }
        return (track, clip, asset)
    }

    var beatAnalysisCoversSelection: Bool {
        guard let record = beatAnalysis, record.projectID == project.id, let (_, clip, asset) = beatSelection, asset.id == record.assetID else { return false }
        return record.sourceStart <= clip.sourceStart && record.sourceStart + record.duration >= clip.sourceStart + clip.sourceDuration
    }

    /// Finds the beats of the selected clip's sound (read-only). `tempo` forces a tempo (×2 / ÷2 of the last result).
    func analyzeBeats(tempo forced: Double? = nil) {
        guard !busyDocument else { return }
        guard let (_, clip, asset) = beatSelection else { error = UIL10n.text("박자는 소리가 있는 클립을 선택한 뒤 찾습니다."); return }
        guard clip.sourceDuration.seconds <= BeatDetector.maximumSeconds else { error = UIL10n.text("박자는 한 번에 30분까지 찾습니다. 클립을 나눈 뒤 실행하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), projectID = project.id
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.beat.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let analysis = try await BeatDetector.analyze(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration, tempo: forced) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.beat.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "beat.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project.id == projectID else { return }
                beatAnalysis = BeatAnalysisRecord(analysis: analysis, assetID: asset.id, projectID: projectID, sourceStart: clip.sourceStart, duration: clip.sourceDuration)
                message = UIL10n.format("ui.beat.found", analysis.tempo, analysis.beats.count)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("박자 찾기 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("박자 찾기 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }

    func beatTimes(every: Int) -> [MediaTime] {
        guard beatAnalysisCoversSelection, let record = beatAnalysis, let (_, clip, _) = beatSelection else { return [] }
        return BeatEditing.timelineBeats(record, clip: clip, frameRate: frameRate, every: every)
    }

    /// Adds markers on every `every` beats of the selected clip (one Undo step). Markers are snap points when dragging clips.
    @discardableResult
    func addBeatMarkers(every: Int) -> Bool {
        guard !busyDocument else { return false }
        let times = beatTimes(every: every)
        guard !times.isEmpty else { error = UIL10n.text("먼저 박자를 찾으세요."); return false }
        let sequence = BeatEditing.addingMarkers(to: project.sequence, times: times, prefix: UIL10n.text(every >= 4 ? "마디" : "박자"))
        guard sequence != project.sequence else { message = UIL10n.text("선택한 위치에는 이미 마커가 있습니다."); return true }
        let added = (sequence.markers?.count ?? 0) - (project.sequence.markers?.count ?? 0)
        guard perform(.replaceSequence(sequence)) else { return false }
        message = UIL10n.format("ui.beat.markers", added)
        return true
    }
}
