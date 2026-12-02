import Foundation
import AVFoundation
import JHCutCore

// MARK: - Video scopes and colour match (U9, 2026-11-01)

extension EditorModel {
    // MARK: Scopes

    /// Scopes of the previewed frame at the playhead, rendered exactly as the viewer shows it.
    func refreshScopes() {
        scopeTask?.cancel()
        // While a rebuild runs the item on screen is the previous edit: keep the last scopes.
        guard !isBuilding else { return }
        guard let item = player.currentItem else { scopeAnalysis = nil; scopeTime = nil; return }
        let asset = item.asset, composition = item.videoComposition, time = player.currentTime()
        scopeTask = Task { [weak self] in
            let generator = AVAssetImageGenerator(asset: asset)
            generator.videoComposition = composition
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            generator.maximumSize = CGSize(width: 640, height: 640)
            guard let (image, actual) = try? await generator.image(at: time), !Task.isCancelled else { return }
            let analysis = await Task.detached(priority: .userInitiated) { ColorScopes.analyze(image) }.value
            guard !Task.isCancelled, let self else { return }
            self.scopeAnalysis = analysis; self.scopeTime = actual.seconds
        }
    }

    // MARK: Colour match

    /// A picture clip whose colour can be matched or used as the reference.
    var colorMatchSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, track.kind == .video || track.kind == .overlay, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.supported, asset.kind == .video || asset.kind == .image else { return nil }
        return (track, clip, asset)
    }

    /// The reference clip while it is still in the timeline.
    var colorMatchReference: Clip? {
        guard let id = colorMatchReferenceID else { return nil }
        return project.sequence.tracks.lazy.flatMap(\.clips).first { $0.id == id && $0.title == nil }
    }

    var colorMatchProblem: String? {
        guard let (track, clip, _) = colorMatchSelection else { return UIL10n.text("색을 맞출 영상 또는 사진 클립을 선택하세요.") }
        guard let reference = colorMatchReference else { return UIL10n.text("먼저 기준이 될 클립을 선택하고 ‘기준으로 지정’을 누르세요.") }
        guard reference.id != clip.id else { return UIL10n.text("기준 클립과 다른 클립을 선택하세요.") }
        guard !track.isLocked else { return UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요.") }
        if clip.visual?.chromaKey != nil || clip.visual?.greenScreen != nil { return UIL10n.text("크로마키를 쓰는 클립은 색이 바뀌면 키도 달라집니다. 크로마키를 끈 뒤 맞추세요.") }
        return nil
    }

    func setColorMatchReference() {
        guard let (_, clip, _) = colorMatchSelection else { return }
        colorMatchReferenceID = clip.id
        message = UIL10n.format("ui.color.referenceSet", clip.name)
    }

    /// Matches the selected clip's colour to the reference clip: frames of both are rendered with their current
    /// settings, and the match is stored as the clip's LUT (its existing LUT folded in) in one Undo step.
    func matchColorToReference(strength: Double) {
        guard !busyDocument else { return }
        if let problem = colorMatchProblem { error = problem; return }
        guard let (track, clip, asset) = colorMatchSelection, let reference = colorMatchReference,
              let referenceAsset = project.assets.first(where: { $0.id == reference.assetID }) else { return }
        let snapshot = project, baseURL = mediaBaseURL
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.text("색 맞추는 중…")
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identities = [try await EditorSourceIdentity.capture(asset.resolvedURL(relativeTo: baseURL)),
                                  try await EditorSourceIdentity.capture(referenceAsset.resolvedURL(relativeTo: baseURL))]
                let targetFrames = try await ColorMatch.renderedFrames(project: snapshot, clip: clip, documentURL: baseURL, count: asset.kind == .image ? 1 : 8)
                acceptProductivityProgress(UIL10n.text("색 맞추는 중…"), ticket: ticket)
                let referenceFrames = try await ColorMatch.renderedFrames(project: snapshot, clip: reference, documentURL: baseURL, count: referenceAsset.kind == .image ? 1 : 8)
                try Task.checkCancellation()
                let base = clip.visual?.lut, lutName = UIL10n.format("ui.color.lutName", reference.name)
                let measured = await Task.detached(priority: .userInitiated) { () -> (target: ColorStatistics, goal: ColorStatistics, lut: CubeLUT)? in
                    guard let target = ColorMatch.sample(of: targetFrames), let goal = ColorMatch.sample(of: referenceFrames) else { return nil }
                    let transfer = ColorMatch.transfer(from: target, to: goal, strength: strength)
                    return (target.statistics, goal.statistics, ColorMatch.lut(transfer, base: base, name: lutName))
                }.value
                guard let measured else { throw ProjectError(UIL10n.text("색을 잴 화면을 만들지 못했습니다.")) }
                try await checkpointAsyncJob(ticket, "colorMatch.beforeApply")
                for identity in identities { try await identity.validate() }
                try validateAsyncJob(ticket)
                guard project == snapshot, mediaBaseURL == baseURL else { throw ProjectError(UIL10n.text("작업 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                var value = clip
                var visual = value.visual ?? VisualAdjustments()
                visual.lut = measured.lut; value.visual = visual
                guard perform(.updateClip(trackID: track.id, clip: value)) else { return }
                colorMatchStatistics = ColorMatchRecord(target: measured.target, reference: measured.goal, clipID: clip.id, referenceID: reference.id)
                message = UIL10n.format("ui.color.matched", reference.name)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled || error is CancellationError { message = UIL10n.text("색 맞추기 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("색 맞추기 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }
}
