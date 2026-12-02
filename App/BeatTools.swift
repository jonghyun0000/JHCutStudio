import SwiftUI
import JHCutCore

/// Audio section: find the beat of music and mark it, so clips can be dragged onto the beat.
struct BeatTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @State private var every = 1

    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup("박자 찾기") {
            VStack(alignment: .leading, spacing: 8) {
                Text("음악의 박자를 찾아 마커로 표시합니다. 클립을 끌면 마커에 붙어서 박자에 맞춰 자르기 쉬워집니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                if model.productivityBusy {
                    ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                    Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
                } else {
                    Button(UIL10n.text(model.beatAnalysisCoversSelection ? "다시 찾기" : "박자 찾기")) { model.analyzeBeats() }
                        .buttonStyle(.jhTool).disabled(model.beatSelection == nil || model.busyDocument)
                }
                if model.beatAnalysisCoversSelection, let record = model.beatAnalysis {
                    Text(UIL10n.format("ui.beat.tempo", record.analysis.tempo, Int((record.analysis.confidence * 100).rounded()))).font(JH.Font.caption)
                    HStack {
                        Button("템포 ×2") { model.analyzeBeats(tempo: record.analysis.tempo * 2) }.disabled(record.analysis.tempo * 2 > 300)
                        Button("템포 ÷2") { model.analyzeBeats(tempo: record.analysis.tempo / 2) }.disabled(record.analysis.tempo / 2 < 30)
                    }.buttonStyle(.jhTool).font(JH.Font.micro)
                    Text("빠른 곡은 절반 템포로, 느린 곡은 두 배 템포로 잡힐 수 있습니다. 들어 보고 맞는 쪽을 고르세요.").font(JH.Font.micro).foregroundStyle(.secondary)
                    Picker("마커 간격", selection: $every) {
                        Text("매 박자").tag(1); Text("2박자마다").tag(2); Text("마디마다 (4박자)").tag(4)
                    }.font(JH.Font.caption)
                    Button(UIL10n.format("ui.beat.add", model.beatTimes(every: every).count)) { model.addBeatMarkers(every: every) }
                        .buttonStyle(.jhTool).disabled(model.beatTimes(every: every).isEmpty)
                }
            }
        }
    }
}
