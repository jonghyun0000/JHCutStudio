import SwiftUI
import JHCutCore

/// Inspector section: let the crop follow faces / people when the clip's shape differs from the sequence.
struct ReframeTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    let asset: MediaAsset
    let clip: Clip

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Text("화면 비율이 달라 잘리는 영상에서, 가운데 대신 얼굴·사람·눈에 띄는 대상을 따라가도록 위치 키프레임을 만듭니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            if !model.reframeMatters(for: asset) {
                Text("이 클립은 시퀀스와 화면 비율이 같아 잘리는 부분이 없습니다.").font(JH.Font.caption)
            }
            Text(UIL10n.format("ui.reframe.smoothing", model.reframeSmoothing)).font(JH.Font.caption)
            Slider(value: $model.reframeSmoothing.snapped(0.1), in: ReframeAnalyzer.smoothingRange).accessibilityLabel(Text("따라가는 부드러움"))
            Text("값이 클수록 화면이 차분하게 움직이고, 작을수록 빠르게 따라갑니다.").font(JH.Font.micro).foregroundStyle(.secondary)
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                Button(UIL10n.text(model.reframeAnalysisCoversSelection ? "다시 분석" : "피사체 분석")) { model.analyzeReframe() }
                    .buttonStyle(.jhTool).disabled(model.busyDocument)
            }
            if model.reframeAnalysisCoversSelection {
                HStack {
                    if (clip.keyframes ?? []).isEmpty {
                        Button("따라가기 적용") { model.applyReframe() }.buttonStyle(.jhPrimary)
                    } else {
                        Button("키프레임 바꾸기") { model.applyReframe(replacingKeyframes: true) }.buttonStyle(.jhTool)
                    }
                    Button("해제") { model.removeReframe() }.buttonStyle(.jhTool)
                }
                Text("적용과 해제는 각각 한 번의 실행취소로 되돌릴 수 있습니다. ‘키프레임 바꾸기’는 이 클립의 기존 키프레임을 모두 따라가기 키프레임으로 바꿉니다.").font(JH.Font.micro).foregroundStyle(.secondary)
            }
        }
    }
}
