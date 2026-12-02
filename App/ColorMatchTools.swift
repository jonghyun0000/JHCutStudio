import SwiftUI
import JHCutCore

/// Inspector section: match this clip's colour to a reference clip (stored as the clip's LUT, one Undo step).
struct ColorMatchTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var strength = 1.0

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Text("다른 카메라·다른 시간에 찍은 컷의 밝기와 색을 기준 클립에 맞춥니다. 결과는 이 클립의 LUT로 저장되고 한 번의 실행취소로 되돌릴 수 있습니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            if let reference = model.colorMatchReference {
                Text(UIL10n.format("ui.color.reference", reference.name)).font(JH.Font.caption)
            } else {
                Text("기준 클립이 아직 없습니다.").font(JH.Font.caption).foregroundStyle(.secondary)
            }
            Button(UIL10n.text(model.colorMatchReferenceID == clip.id ? "이 클립이 기준입니다" : "이 클립을 기준으로 지정")) { model.setColorMatchReference() }
                .buttonStyle(.jhTool).disabled(model.colorMatchSelection == nil || model.colorMatchReferenceID == clip.id)
            Text(UIL10n.format("ui.color.strength", Int((strength * 100).rounded()))).font(JH.Font.caption)
            Slider(value: $strength.snapped(0.05), in: 0...1).accessibilityLabel(Text("색 맞추기 강도"))
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                Button("기준 클립에 색 맞추기") { model.matchColorToReference(strength: strength) }
                    .buttonStyle(.jhTool).disabled(model.colorMatchProblem != nil || model.busyDocument)
            }
            if model.colorMatchReferenceID != clip.id, let problem = model.colorMatchProblem { Text(problem).font(JH.Font.micro).foregroundStyle(.secondary) }
            if let record = model.colorMatchStatistics, record.clipID == clip.id {
                Text(UIL10n.format("ui.color.summary", record.target.lightness[3], record.reference.lightness[3], record.reference.meanA - record.target.meanA, record.reference.meanB - record.target.meanB))
                    .font(JH.Font.micro).foregroundStyle(.secondary)
            }
            Text("같은 장소·비슷한 피사체일 때 가장 잘 맞습니다. 전혀 다른 장면이면 색이 기준 장면 쪽으로 끌려갈 수 있으니 확인하세요.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
        }
    }
}
