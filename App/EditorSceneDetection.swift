import Foundation
import JHCutCore

// MARK: - Scene detection (U2, 2026-10-31)

extension EditorModel {
    /// The selected clip when it is a video clip whose shots can be analysed.
    var sceneSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.kind == .video else { return nil }
        return (track, clip, asset)
    }

    /// Detected shot changes that fall inside the selected clip (empty when there is no matching analysis).
    var sceneSplitPoints: [SceneSplitPoint] {
        guard let record = sceneAnalysis, record.projectID == project.id, let (_, clip, asset) = sceneSelection, asset.id == record.assetID else { return [] }
        return SceneEditing.points(record, clip: clip, frameRate: frameRate)
    }

    /// Whether the stored analysis covers the selected clip's source range.
    var sceneAnalysisCoversSelection: Bool {
        guard let record = sceneAnalysis, record.projectID == project.id, let (_, clip, asset) = sceneSelection, asset.id == record.assetID else { return false }
        let analysed = record.result.sourceStart...(record.result.sourceStart + record.result.duration)
        return analysed.contains(clip.sourceStart) && analysed.contains(clip.sourceStart + clip.sourceDuration)
    }

    /// Reads the selected clip's frames (read-only, cancellable) and lists shot changes. Changes nothing in the document.
    func analyzeScenes() {
        guard !busyDocument else { return }
        guard let (_, clip, asset) = sceneSelection else { error = UIL10n.text("장면 감지는 선택한 영상 클립에서 할 수 있습니다."); return }
        guard clip.sourceDuration.seconds <= SceneDetector.maximumSeconds else { error = UIL10n.text("장면 감지는 한 번에 2시간까지 분석합니다. 클립을 나눈 뒤 분석하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), projectID = project.id, options = SceneDetectionOptions(sensitivity: sceneSensitivity)
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.scene.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let result = try await SceneDetector.analyze(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration, options: options) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.scene.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "scene.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project.id == projectID else { return }
                sceneAnalysis = SceneAnalysisRecord(result: result, assetID: asset.id, projectID: projectID)
                selectedSceneCutIDs = Set(result.cuts.map(\.id))
                message = UIL10n.format("ui.scene.found", result.cuts.count, result.elapsedSeconds)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("장면 감지 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("장면 감지 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }

    /// Splits the selected clip at every checked shot change (one Undo step).
    @discardableResult
    func splitAtSelectedScenes() -> Bool {
        guard !busyDocument, let (track, clip, _) = sceneSelection else { return false }
        guard !track.isLocked else { error = UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요."); return false }
        let chosen = sceneSplitPoints.filter { selectedSceneCutIDs.contains($0.id) }
        guard !chosen.isEmpty else { error = UIL10n.text("나눌 장면 전환을 먼저 선택하세요."); return false }
        let commands = SceneEditing.splitCommands(trackID: track.id, clip: clip, points: chosen)
        guard perform(.batch(commands)) else { return false }
        message = UIL10n.format("ui.scene.split", commands.count)
        return true
    }

    /// Adds a marker at every checked shot change (one Undo step).
    @discardableResult
    func addSceneMarkers() -> Bool {
        guard !busyDocument else { return false }
        let chosen = sceneSplitPoints.filter { selectedSceneCutIDs.contains($0.id) }
        guard !chosen.isEmpty else { error = UIL10n.text("마커로 추가할 장면 전환을 먼저 선택하세요."); return false }
        let sequence = SceneEditing.addingMarkers(to: project.sequence, points: chosen, namePrefix: UIL10n.text("장면"))
        guard sequence != project.sequence else { message = UIL10n.text("선택한 위치에는 이미 마커가 있습니다."); return true }
        let added = (sequence.markers?.count ?? 0) - (project.sequence.markers?.count ?? 0)
        guard perform(.replaceSequence(sequence)) else { return false }
        message = UIL10n.format("ui.scene.markers", added)
        return true
    }
}
