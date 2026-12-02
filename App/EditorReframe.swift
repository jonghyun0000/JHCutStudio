import Foundation
import CoreGraphics
import JHCutCore

// MARK: - Automatic reframing (U5, 2026-10-31)

extension EditorModel {
    var reframeSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, track.kind == .video || track.kind == .overlay, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.kind == .video else { return nil }
        return (track, clip, asset)
    }

    var canvasSize: CGSize { CGSize(width: project.sequence.width, height: project.sequence.height) }

    /// Whether the clip is cropped by the canvas (its shape differs from the sequence), so following the subject matters.
    func reframeMatters(for asset: MediaAsset) -> Bool {
        guard asset.width > 0, asset.height > 0 else { return false }
        return abs(Double(asset.width) / Double(asset.height) - Double(project.sequence.width) / Double(project.sequence.height)) > 0.02
    }

    var reframeAnalysisCoversSelection: Bool {
        guard let record = reframeAnalysis, record.projectID == project.id, let (_, clip, asset) = reframeSelection, asset.id == record.assetID else { return false }
        return record.path.sourceStart <= clip.sourceStart && record.path.sourceStart + record.path.duration >= clip.sourceStart + clip.sourceDuration - MediaTime(1, 4)
    }

    func analyzeReframe() {
        guard !busyDocument else { return }
        guard let (_, clip, asset) = reframeSelection else { error = UIL10n.text("자동 리프레임은 선택한 영상 클립에서 할 수 있습니다."); return }
        guard clip.sourceDuration.seconds <= ReframeAnalyzer.maximumSeconds else { error = UIL10n.text("자동 리프레임은 한 번에 20분까지 분석합니다. 클립을 나눈 뒤 분석하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), projectID = project.id
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.reframe.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let path = try await ReframeAnalyzer.analyze(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.reframe.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "reframe.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project.id == projectID else { return }
                reframeAnalysis = ReframeAnalysisRecord(path: path, assetID: asset.id, projectID: projectID)
                message = UIL10n.format("ui.reframe.found", Int((path.coverage * 100).rounded()))
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("자동 리프레임 분석 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("자동 리프레임 분석 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }

    /// Writes position keyframes that follow the subject (one Undo step). Existing keyframes are only replaced on request.
    @discardableResult
    func applyReframe(replacingKeyframes: Bool = false) -> Bool {
        guard !busyDocument, let (track, clip, _) = reframeSelection else { return false }
        guard !track.isLocked else { error = UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요."); return false }
        guard reframeAnalysisCoversSelection, let record = reframeAnalysis else { error = UIL10n.text("먼저 피사체를 분석하세요."); return false }
        guard replacingKeyframes || (clip.keyframes ?? []).isEmpty else { error = UIL10n.text("이 클립에는 이미 키프레임이 있습니다. 바꾸려면 ‘키프레임 바꾸기’를 누르세요."); return false }
        let result = ReframeAnalyzer.keyframes(for: clip, path: record.path, canvas: canvasSize, smoothing: reframeSmoothing)
        var value = clip; value.transform = result.base; value.keyframes = result.keyframes.isEmpty ? nil : result.keyframes
        guard perform(.updateClip(trackID: track.id, clip: value)) else { return false }
        message = UIL10n.format("ui.reframe.applied", result.keyframes.count)
        return true
    }

    /// Back to a centred crop (one Undo step).
    @discardableResult
    func removeReframe() -> Bool {
        guard !busyDocument, let (track, clip, _) = reframeSelection, !track.isLocked else { return false }
        var value = clip; value.keyframes = nil; value.transform.x = 0; value.transform.y = 0
        guard value != clip, perform(.updateClip(trackID: track.id, clip: value)) else { return false }
        message = UIL10n.text("자동 리프레임을 해제했습니다. 가운데를 기준으로 자릅니다.")
        return true
    }
}
