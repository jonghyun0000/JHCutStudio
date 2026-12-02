import SwiftUI
import JHCutCore

/// Inspector section: find stand-alone 15–60 s moments in a long clip and turn chosen ones into vertical shorts.
struct ShortsTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @State private var target = 30.0
    @State private var count = 5
    @State private var keywordText = ""
    @State private var chosen: Set<Int> = []
    @State private var followSubject = true

    private var options: ShortsOptions {
        let keywords = keywordText.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return ShortsOptions(targetSeconds: target, minimumSeconds: min(15, target), maximumSeconds: max(60, target), count: count, keywords: keywords)
    }

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Text("긴 영상에서 따로 올려도 되는 15~60초 구간을 찾아 세로 쇼츠 버전으로 만듭니다. 원문 자막이 있으면 문장 경계에서 자릅니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            Picker("목표 길이", selection: $target) {
                ForEach(ShortsOptions.targets, id: \.self) { Text(UIL10n.format("ui.shorts.seconds", Int($0))).tag($0) }
            }.font(JH.Font.caption)
            Stepper(UIL10n.format("ui.shorts.count", count), value: $count, in: 1...10).font(JH.Font.caption)
            TextField("강조 키워드 (쉼표로 구분)", text: $keywordText).textFieldStyle(.roundedBorder).font(JH.Font.label)
                .accessibilityLabel(Text("강조 키워드"))
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                Button(UIL10n.text(model.shortsAnalysisCoversSelection ? "다시 분석" : "쇼츠 후보 찾기")) { model.analyzeShorts(); chosen = [] }
                    .buttonStyle(.jhTool).disabled(model.busyDocument)
            }
            if model.shortsAnalysisCoversSelection {
                if model.transcriptSentences.isEmpty {
                    Text("자동 자막을 먼저 만들면 문장 단위로 더 자연스럽게 자르고, 말소리 비율도 더 정확해집니다.").font(JH.Font.micro).foregroundStyle(.orange)
                }
                switch model.shortsCandidates(options: options) {
                case .success(let candidates):
                    if candidates.isEmpty {
                        Text("조건에 맞는 구간이 없습니다. 목표 길이를 줄여 보세요.").font(JH.Font.caption)
                    } else {
                        ForEach(candidates) { candidate in row(candidate) }
                        let picked = candidates.filter { chosen.contains($0.id) }
                        Toggle("피사체 따라가기 (자동 리프레임)", isOn: $followSubject).toggleStyle(.checkbox).font(JH.Font.caption)
                        Button(UIL10n.format("ui.shorts.make", picked.count)) {
                            if followSubject { model.createShortsFollowingSubject(picked); chosen = [] }
                            else if model.createShorts(picked) { chosen = [] }
                        }.buttonStyle(.jhPrimary).disabled(picked.isEmpty)
                        Text("각 쇼츠는 독립된 1080×1920 버전으로 만들어지고, 한 번의 실행취소로 모두 되돌릴 수 있습니다. 프로젝트 속성의 ‘비율별 독립 버전’에서 원본으로 돌아갈 수 있습니다. 점수는 말소리·소리 크기·키워드 같은 측정값이며 재미를 보장하지 않습니다.")
                            .font(JH.Font.micro).foregroundStyle(.secondary)
                    }
                case .failure(let failure):
                    Text(failure.localizedDescription).font(JH.Font.micro).foregroundStyle(.orange)
                }
            }
        }
    }

    private func row(_ candidate: ShortsCandidate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Toggle(isOn: Binding(get: { chosen.contains(candidate.id) }, set: { on in if on { chosen.insert(candidate.id) } else { chosen.remove(candidate.id) } })) { EmptyView() }
                    .toggleStyle(.checkbox).labelsHidden().accessibilityLabel(Text(EditorModel.shortName(candidate.id + 1, candidate)))
                Button(UIL10n.format("ui.shorts.range", timecode(candidate.timelineStart.seconds, fps: model.frameRate.fps), candidate.duration.seconds)) { model.previewShortsCandidate(candidate) }
                    .buttonStyle(.borderless).font(JH.Font.numeric(10)).help(Text("이 구간을 반복 재생합니다"))
                Spacer()
                Text(UIL10n.format("ui.shorts.score", Int((max(0, candidate.score) * 100).rounded()))).font(JH.Font.micro).foregroundStyle(.secondary)
            }
            if !candidate.firstSentence.isEmpty { Text("“" + candidate.firstSentence + "”").font(JH.Font.micro).lineLimit(2) }
            Text(candidate.reasons.map(Self.label).joined(separator: " · ")).font(JH.Font.micro).foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }

    static func label(_ reason: ShortsReason) -> String {
        switch reason {
        case .speech(let percent): return UIL10n.format("ui.shorts.reason.speech", percent)
        case .loudMoments(let count): return UIL10n.format("ui.shorts.reason.loud", count)
        case .soundEvents(let count): return UIL10n.format("ui.shorts.reason.events", count)
        case .keyword(let word, let count): return UIL10n.format("ui.shorts.reason.keyword", word, count)
        case .sceneChanges(let count): return UIL10n.format("ui.shorts.reason.scenes", count)
        case .strongOpening: return UIL10n.text("시작부터 말소리")
        case .quiet(let percent): return UIL10n.format("ui.shorts.reason.quiet", percent)
        }
    }
}
