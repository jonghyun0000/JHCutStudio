import Foundation
import JHCutCore

// MARK: - Text-based editing (U1, 2026-10-31)

extension EditorModel {
    var transcriptSentences: [TranscriptSentence] { TranscriptEditing.sentences(in: project) }

    func transcriptOptions(includePauses: Bool) -> TranscriptCutOptions {
        TranscriptCutOptions(includeFollowingPause: includePauses)
    }

    /// The plan for the current document, or the reason it cannot be made. Pure; changes nothing.
    func transcriptPlan(selected: Set<UUID>, mode: TranscriptCutMode, includePauses: Bool) -> Result<TranscriptCutPlan, Error> {
        Result { try TranscriptEditing.makePlan(project: project, selected: selected, mode: mode, options: transcriptOptions(includePauses: includePauses)) }
    }

    /// Removes the chosen sentences (or everything except them) from every track as one Undo step.
    @discardableResult
    func applyTranscriptCut(selected: Set<UUID>, mode: TranscriptCutMode, includePauses: Bool) -> Bool {
        guard !busyDocument else { error = UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요."); return false }
        guard !selected.isEmpty else { error = UIL10n.text("편집할 문장을 먼저 선택하세요."); return false }
        do {
            let plan = try TranscriptEditing.makePlan(project: project, selected: selected, mode: mode, options: transcriptOptions(includePauses: includePauses))
            guard !plan.cuts.isEmpty else { error = UIL10n.text("선택한 문장으로 잘라 낼 구간이 없습니다."); return false }
            let count = mode == .removeSelected ? plan.removedSentenceIDs.count : selected.count
            return try commitTranscript(plan, count: count, messageKey: mode == .removeSelected ? "ui.transcript.applied.remove" : "ui.transcript.applied.keep")
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func seekToSentence(_ sentence: TranscriptSentence) {
        seek(max(0, sentence.start.seconds - 0.1))
    }
}

extension EditorModel {
    func transcriptWordPlan(selected: Set<TranscriptWordID>, mode: TranscriptCutMode) -> Result<TranscriptCutPlan, Error> {
        Result { try TranscriptEditing.makeWordPlan(project: project, selected: selected, mode: mode) }
    }

    /// Apply the plan that was displayed, so a changed document cannot be recut using stale word indices.
    @discardableResult
    func applyTranscriptWordPlan(_ plan: TranscriptCutPlan, selectedCount: Int) -> Bool {
        guard !busyDocument else { error = UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요."); return false }
        guard selectedCount > 0, !plan.cuts.isEmpty else { error = UIL10n.text("편집할 단어를 먼저 선택하세요."); return false }
        do {
            return try commitTranscript(plan, count: selectedCount, messageKey: "선택 단어 %ld개 · %.2f초 삭제됨")
        } catch {
            self.error = UIL10n.message(error.localizedDescription)
            return false
        }
    }

    /// Plays the timeline from just before a proposed deletion so the user can hear both boundaries.
    func playFromTranscriptCut(_ cut: TimelineCut, plan preview: TranscriptCutPlan) {
        guard !busyDocument, !isBuilding, plan != nil, preview.matches(project), preview.cuts.contains(cut) else { return }
        pausePlayback()
        loopEnabled = false
        seek(max(0, cut.start.seconds - 0.25))
        togglePlay()
    }

    private func commitTranscript(_ plan: TranscriptCutPlan, count: Int, messageKey: String) throws -> Bool {
        let sequence = try plan.applying(to: project)
        let oldPlayhead = MediaTime(seconds: playhead)
        pausePlayback()
        stopAudition()
        error = nil
        guard perform(.replaceSequence(sequence)) else { return false }
        loopEnabled = false
        if let mapped = try? TimelineCutting.mapped(oldPlayhead, removing: plan.cuts) {
            seek(max(0, min(sequence.duration.seconds, mapped.seconds)))
        }
        message = UIL10n.format(messageKey, count, plan.removedDuration.seconds)
        return true
    }
}
