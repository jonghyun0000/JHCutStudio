import Foundation
import JHCutCore

// MARK: - Privacy masks (U6, 2026-10-31)

extension EditorModel {
    var privacySelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, track.kind == .video || track.kind == .overlay, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.kind == .video || asset.kind == .image else { return nil }
        return (track, clip, asset)
    }

    /// Source time (seconds) under the playhead inside the selected clip, if the playhead is on it.
    var privacyPlayheadSource: Double? {
        guard let (_, clip, _) = privacySelection else { return nil }
        let local = playhead - clip.start.seconds
        guard local >= 0, local <= clip.duration.seconds else { return nil }
        return clip.sourceStart.seconds + local * (clip.playbackRate ?? PlaybackRate()).multiplier
    }

    @discardableResult
    private func storePrivacyMasks(_ masks: [PrivacyMask], message text: String) -> Bool {
        guard let (track, clip, _) = privacySelection else { return false }
        guard !track.isLocked else { error = UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요."); return false }
        var value = clip; value.privacyMasks = masks.isEmpty ? nil : masks
        guard value != clip, perform(.updateClip(trackID: track.id, clip: value)) else { return false }
        message = text
        return true
    }

    /// Finds every face in the selected clip and hides each with its own mosaic (one Undo step).
    func findFacesForPrivacy() {
        guard !busyDocument else { return }
        guard let (track, clip, asset) = privacySelection, asset.kind == .video else { error = UIL10n.text("얼굴 찾기는 선택한 영상 클립에서 할 수 있습니다."); return }
        guard !track.isLocked else { error = UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요."); return }
        guard clip.sourceDuration.seconds <= PrivacyAnalyzer.maximumSeconds else { error = UIL10n.text("얼굴 찾기는 한 번에 20분까지 분석합니다. 클립을 나눈 뒤 분석하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), snapshot = project
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.privacy.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let found = try await PrivacyAnalyzer.findFaces(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration, namePrefix: UIL10n.text("얼굴")) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.privacy.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "privacy.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project == snapshot else { throw ProjectError(UIL10n.text("분석 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                guard !found.isEmpty else { message = UIL10n.text("이 클립에서 얼굴을 찾지 못했습니다. 필요한 곳은 영역을 직접 추가하세요."); productivityStatus = message; return }
                let existing = clip.privacyMasks ?? []
                let offset = existing.filter { $0.name.hasPrefix(UIL10n.text("얼굴") + " ") }.count
                let renamed = found.enumerated().map { index, mask -> PrivacyMask in var copy = mask; copy.name = "\(UIL10n.text("얼굴")) \(offset + index + 1)"; return copy }
                storePrivacyMasks(existing + renamed, message: UIL10n.format("ui.privacy.found", renamed.count))
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("얼굴 찾기 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("얼굴 찾기 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }

    /// Adds a fixed region in the middle of the picture to place by hand (one Undo step).
    @discardableResult
    func addPrivacyRegion() -> Bool {
        guard !busyDocument, let (_, clip, _) = privacySelection else { return false }
        let existing = clip.privacyMasks ?? []
        let number = existing.filter { $0.name.hasPrefix(UIL10n.text("영역") + " ") }.count + 1
        let mask = PrivacyMask(name: "\(UIL10n.text("영역")) \(number)", shape: .rectangle, padding: 0,
                               regions: [PrivacyRegion(time: clip.sourceStart.seconds, centerX: 0.5, centerY: 0.5, width: 0.3, height: 0.2)])
        return storePrivacyMasks(existing + [mask], message: UIL10n.text("가릴 영역을 추가했습니다. 위치와 크기를 조절하세요."))
    }

    @discardableResult
    func updatePrivacyMask(_ mask: PrivacyMask) -> Bool {
        guard !busyDocument, let (_, clip, _) = privacySelection, var masks = clip.privacyMasks, let index = masks.firstIndex(where: { $0.id == mask.id }) else { return false }
        if let problem = mask.validationProblem { error = problem; return false }
        masks[index] = mask
        return storePrivacyMasks(masks, message: UIL10n.text("가림 설정을 바꿨습니다."))
    }

    @discardableResult
    func removePrivacyMask(_ id: UUID) -> Bool {
        guard !busyDocument, let (_, clip, _) = privacySelection, let masks = clip.privacyMasks, masks.contains(where: { $0.id == id }) else { return false }
        return storePrivacyMasks(masks.filter { $0.id != id }, message: UIL10n.text("가림 영역을 지웠습니다."))
    }

    /// Follows the mask's current region from the playhead through the whole clip (forwards and backwards).
    func trackPrivacyMask(_ id: UUID) {
        guard !busyDocument else { return }
        guard let (track, clip, asset) = privacySelection, asset.kind == .video, let mask = clip.privacyMasks?.first(where: { $0.id == id }) else { return }
        guard !track.isLocked else { error = UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요."); return }
        guard let at = privacyPlayheadSource, let region = mask.region(at: at) ?? mask.regions.first else { error = UIL10n.text("재생 위치를 이 클립 안으로 옮긴 뒤 따라가기를 시작하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), snapshot = project
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.privacy.tracking", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let path = try await PrivacyAnalyzer.track(url: url, region: region, at: MediaTime(seconds: at), start: clip.sourceStart, end: clip.sourceStart + clip.sourceDuration) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.privacy.tracking", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "privacyTrack.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project == snapshot else { throw ProjectError(UIL10n.text("분석 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                var updated = mask; updated.regions = path; updated.holdSeconds = 0.35
                // This job still counts as running here, so store directly (updatePrivacyMask refuses while busy).
                if let problem = updated.validationProblem { throw ProjectError(problem) }
                let masks = (clip.privacyMasks ?? []).map { $0.id == updated.id ? updated : $0 }
                if storePrivacyMasks(masks, message: UIL10n.text("가림 설정을 바꿨습니다.")) {
                    let seconds = (path.last?.time ?? at) - (path.first?.time ?? at)
                    message = UIL10n.format("ui.privacy.tracked", seconds); productivityStatus = message
                }
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("영역 따라가기 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("영역 따라가기 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }
}
