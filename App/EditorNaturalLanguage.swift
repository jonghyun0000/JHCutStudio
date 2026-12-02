import Foundation
import JHCutCore

// MARK: - Natural-language editing (U4, 2026-10-31)

/// What the editor understood from a request; nothing has changed yet.
struct NLInterpretation {
    let request: String
    let scope: CommandTarget
    let intents: [NLIntent]
    let plan: NLEditPlan?
    /// Clauses read by the on-device model rather than the rule parser.
    let modelClauses: [String]
    enum Rejection { case diagnostic(String), parse(NLParseFailure) }
    let rejection: Rejection?
    @MainActor var failure: String? {
        switch rejection {
        case .diagnostic(let key): return UIL10n.text(key)
        case .parse(let details): return EditorModel.describe(details)
        case nil: return nil
        }
    }
}

/// Keeps the primary clip as well as the multiselection because analysis tools use the primary clip.
struct CommandTarget: Equatable {
    let revision: UInt64
    let primary: UUID?
    let selection: Set<UUID>
}

extension EditorModel {
    var commandTarget: CommandTarget {
        CommandTarget(revision: asyncDocumentRevision, primary: selectedClipID, selection: commandContext.selectedClipIDs)
    }

    var commandContext: NLContext {
        let ids = selectedClipIDs.isEmpty ? Set([selectedClipID].compactMap { $0 }) : selectedClipIDs
        return NLContext(selectedClipIDs: ids, playhead: frameRate.time(forFrame: Int64((playhead * frameRate.fps).rounded())))
    }

    /// Reads the request (rules first; the on-device model only for clauses the rules cannot read) and builds a
    /// preview plan against the current document. Pure with respect to the document.
    func interpretCommand(_ request: String, allowModel: Bool = true) async -> NLInterpretation {
        let scope = commandTarget, context = commandContext, document = project
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NLInterpretation(request: request, scope: scope, intents: [], plan: nil, modelClauses: [], rejection: .diagnostic("할 일을 입력하세요.")) }
        var intents: [NLIntent] = [], modelClauses: [String] = []
        for clause in NLCommandParser.clauses(trimmed) {
            switch NLCommandParser.parseClause(clause) {
            case .success(let intent): intents.append(intent)
            case .failure(let failure):
                if allowModel, OnDeviceCommandModel.isAvailable, let intent = try? await OnDeviceCommandModel.interpret(clause) {
                    intents.append(intent); modelClauses.append(clause)
                } else {
                    return NLInterpretation(request: request, scope: scope, intents: intents, plan: nil, modelClauses: modelClauses, rejection: .parse(failure))
                }
            }
        }
        do {
            guard scope == commandTarget else { throw ProjectError("ui.nl.targetChanged") }
            let plan = try NLEditPlanner.plan(intents, project: document, context: context)
            return NLInterpretation(request: request, scope: scope, intents: intents, plan: plan, modelClauses: modelClauses, rejection: nil)
        } catch {
            return NLInterpretation(request: request, scope: scope, intents: intents, plan: nil, modelClauses: modelClauses, rejection: .diagnostic(error.localizedDescription))
        }
    }

    static func describe(_ failure: NLParseFailure) -> String {
        switch failure.reason {
        case .empty: return UIL10n.text("할 일을 입력하세요.")
        case .missingTime: return UIL10n.format("ui.nl.fail.time", failure.clause)
        case .missingAmount: return UIL10n.format("ui.nl.fail.amount", failure.clause)
        case .missingText: return UIL10n.format("ui.nl.fail.text", failure.clause)
        case .ambiguous: return UIL10n.format("ui.nl.fail.ambiguous", failure.clause)
        case .unknown: return UIL10n.format("ui.nl.fail.unknown", failure.clause)
        }
    }

    /// Applies a previewed plan: every document change as one Undo step, then the non-document actions.
    @discardableResult
    func applyCommand(_ interpretation: NLInterpretation) -> Bool {
        guard let plan = interpretation.plan else { return false }
        guard !busyDocument else { error = UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요."); return false }
        guard interpretation.scope == commandTarget else { error = UIL10n.text("ui.nl.targetChanged"); return false }
        guard plan.matches(project) else { error = UIL10n.text("해석한 뒤 프로젝트가 바뀌었습니다. 다시 해석하세요."); return false }
        if let sequence = plan.sequence {
            pausePlayback(); stopAudition()
            guard perform(.replaceSequence(sequence)) else { return false }
            seek(min(playhead, sequence.duration.seconds))
        }
        for action in plan.actions {
            switch action {
            case .seek(let time): seek(time.seconds)
            case .undo: undo()
            case .redo: redo()
            case .analyzeSilence:
                if selectedSound != nil { analyzeSilences() } else { message = UIL10n.text("무음을 찾을 소리 있는 클립을 먼저 선택하세요.") }
            case .findScenes:
                if sceneSelection != nil { analyzeScenes() } else { message = UIL10n.text("장면을 찾을 영상 클립을 먼저 선택하세요.") }
            case .findShorts:
                if shortsSelection != nil { analyzeShorts() } else { message = UIL10n.text("쇼츠 후보를 찾을 메인 영상 클립을 먼저 선택하세요.") }
            }
        }
        if plan.sequence != nil { message = UIL10n.format("ui.nl.applied", plan.summaries.count) }
        return true
    }

    /// Human-readable line for one step of the preview.
    func describe(_ summary: NLStepSummary) -> String {
        // m:ss.ss — kept here so the model file does not depend on view code.
        func at(_ seconds: Double) -> String { String(format: "%d:%05.2f", Int(seconds) / 60, seconds - Double(Int(seconds) / 60 * 60)) }
        func target(_ value: NLTarget) -> String {
            switch value { case .music: return UIL10n.text("배경음악"); case .dialogue: return UIL10n.text("대사"); case .selected: return UIL10n.text("선택한 클립"); case .all: return UIL10n.text("모든 소리") }
        }
        switch summary {
        case .remove(let start, let end): return UIL10n.format("ui.nl.remove", at(start), at(end), end - start)
        case .keep(let start, let end): return UIL10n.format("ui.nl.keep", at(start), at(end))
        case .split(let time, let clips): return UIL10n.format("ui.nl.split", at(time), clips)
        case .marker(let time): return UIL10n.format("ui.nl.marker", at(time))
        case .volume(let value, let factor, let absolute, let clips):
            return absolute ? UIL10n.format("ui.nl.volume.set", target(value), Int((factor * 100).rounded()), clips) : UIL10n.format("ui.nl.volume.change", target(value), factor, clips)
        case .mute(let value, let clips): return UIL10n.format("ui.nl.mute", target(value), clips)
        case .speed(let factor, let clip): return UIL10n.format("ui.nl.speed", clip, factor)
        case .title(let text, let start, let duration): return UIL10n.format("ui.nl.title", at(start), duration, text)
        case .fadeIn(let seconds, let clip): return UIL10n.format("ui.nl.fadein", clip, seconds)
        case .fadeOut(let seconds, let clip): return UIL10n.format("ui.nl.fadeout", clip, seconds)
        case .fillers(let count, let seconds): return count == 0 ? UIL10n.text("군말 후보가 없습니다.") : UIL10n.format("ui.nl.fillers", count, seconds)
        case .action(let action):
            switch action {
            case .seek(let time): return UIL10n.format("ui.nl.seek", at(time.seconds))
            case .undo: return UIL10n.text("실행취소")
            case .redo: return UIL10n.text("재실행")
            case .analyzeSilence: return UIL10n.text("무음 후보 분석 시작 · 결과를 확인한 뒤 지웁니다")
            case .findScenes: return UIL10n.text("장면 전환 찾기 시작")
            case .findShorts: return UIL10n.text("쇼츠 후보 찾기 시작")
            }
        }
    }
}
