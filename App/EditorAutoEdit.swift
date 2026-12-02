import Foundation
import JHCutCore

// MARK: - One-click auto edit (2026-11-08)

// `AutoEditOptions` lives in EditorModel.swift, which every editor probe compiles.

extension EditorModel {
    /// Why the auto edit cannot start for the current selection (nil = it can start).
    var autoEditProblem: String? {
        guard let (track, clip) = selected, clip.title == nil, let id = clip.assetID, let asset = project.assets.first(where: { $0.id == id }),
              asset.supported, asset.kind == .audio || asset.hasAudio else { return UIL10n.text("소리가 있는 영상 또는 오디오 클립 하나를 선택하세요.") }
        guard selectedClipIDs.count <= 1 else { return UIL10n.text("자동 편집은 클립 하나에 실행합니다.") }
        guard !track.isLocked else { return UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요.") }
        let options = autoEditOptions
        guard options.cleanVoice || options.captions || options.removeSilence else { return UIL10n.text("실행할 단계를 하나 이상 고르세요.") }
        if options.cleanVoice, let problem = voiceCleanupProblem { return problem }
        if options.captions, !transcriptionReady { return UIL10n.text("자막 단계에는 음성 인식이 필요합니다. 자막 패널에서 인식 엔진을 확인하세요.") }
        return nil
    }
    var autoEditRunning: Bool { autoEditTask != nil }

    func runAutoEdit() {
        guard !busyDocument, autoEditTask == nil else { return }
        if let problem = autoEditProblem { error = problem; return }
        guard let (track, clip) = selected else { return }
        let options = autoEditOptions, previousPreset = transcriptionPresetID, previousTranslate = translateAfterTranscription
        pausePlayback(); stopAudition(); error = nil
        autoEditStep = UIL10n.text("자동 편집 준비 중…")
        autoEditTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var done: [String] = []
            defer {
                self.transcriptionPresetID = previousPreset; self.translateAfterTranscription = previousTranslate
                self.autoEditTask = nil; self.autoEditStep = nil
            }
            @MainActor func select(_ id: UUID) { selectedClipIDs = [id]; selectedClipID = id }
            /// Starts one tool and waits for its job. False when it did not start, failed or was cancelled.
            @MainActor func step(_ label: String, _ start: () -> Void) async -> Bool {
                autoEditStep = label; error = nil
                start()
                await productivityTask?.value
                return !Task.isCancelled && error == nil
            }
            @MainActor func stop() {
                let reason = Task.isCancelled ? UIL10n.text("자동 편집을 멈췄습니다.") : UIL10n.text("자동 편집이 중간에 멈췄습니다.")
                message = reason + (done.isEmpty ? "" : " · " + UIL10n.text("끝난 단계") + ": " + done.joined(separator: " · ")) + " · " + UIL10n.text("끝난 단계는 ⌘Z로 하나씩 되돌릴 수 있습니다.")
            }
            var target = clip.id
            if options.cleanVoice {
                select(target)
                guard await step(UIL10n.text("1/3 · 음성 정리 중…"), { self.cleanVoice(options: VoiceCleanupOptions()) }) else { return stop() }
                // Footage: the cleaned sound is a separate clip connected to the picture. Use it from here on.
                if track.kind != .audio, let cleaned = project.sequence.tracks.flatMap(\.clips).first(where: { $0.connection?.parentID == clip.id && $0.title == nil && $0.assetID != nil }) {
                    target = cleaned.id
                }
                done.append(UIL10n.text("음성 정리"))
            }
            if options.captions {
                select(target)
                if options.highlightWords { transcriptionPresetID = "word-highlight" }
                // Translation (if wanted) runs after the silence cut, from the captions panel.
                translateAfterTranscription = false
                let before = project.sequence.tracks.flatMap(\.clips).filter { CaptionQuery.role(of: $0) == .original }.count
                guard await step(UIL10n.text("2/3 · 자막 만드는 중…"), { self.transcribeSelection() }) else { return stop() }
                let after = project.sequence.tracks.flatMap(\.clips).filter { CaptionQuery.role(of: $0) == .original }.count
                done.append(UIL10n.format("ui.autoedit.captions", max(0, after - before)))
            }
            if options.removeSilence {
                select(target)
                guard await step(UIL10n.text("3/3 · 무음 찾는 중…"), { self.analyzeSilences() }) else { return stop() }
                selectAllSilenceCuts()
                let count = selectedSilenceCutIDs.count
                if count > 0 {
                    let removed = silenceRemovalPlan?.cuts.filter { selectedSilenceCutIDs.contains($0.id) }.reduce(0.0) { $0 + $1.duration.seconds } ?? 0
                    guard await step(UIL10n.text("3/3 · 무음 지우는 중…"), { self.applySilenceRemoval() }) else { return stop() }
                    done.append(UIL10n.format("ui.autoedit.silence", count, removed))
                } else { done.append(UIL10n.text("지울 무음 없음")) }
            }
            if let first = project.sequence.tracks.flatMap(\.clips).first(where: { $0.title == nil && ($0.id == target || $0.lineageID == target) }) { select(first.id) }
            message = UIL10n.text("자동 편집 완료") + " · " + done.joined(separator: " · ") + " · " + UIL10n.text("단계마다 ⌘Z로 되돌릴 수 있습니다.")
            productivityStatus = message
        }
    }

    func cancelAutoEdit() {
        guard let task = autoEditTask else { return }
        task.cancel(); cancelProductivity()
    }
}
