import SwiftUI
import JHCutCore

/// Audio section: remove background noise from speech with Apple's on-device voice isolation.
struct VoiceCleanupTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @State private var strength = VoiceCleanupOptions.defaultStrength
    @State private var clarity = false
    @State private var keepLevel = true

    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup("음성 선명하게") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Apple의 온디바이스 음성 분리로 배경 소음을 줄인 소리 사본을 만들어 이 클립의 소리로 씁니다. 원본 파일은 바뀌지 않고, 한 번의 실행취소로 원래 소리로 돌아갑니다.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
                Text(UIL10n.format("ui.voice.strength", Int((strength * 100).rounded()))).font(JH.Font.caption)
                Slider(value: $strength.snapped(0.05), in: 0...1).accessibilityLabel(Text("음성 정리 강도"))
                Text(UIL10n.format("ui.voice.defaultNote", Int((VoiceCleanupOptions.defaultStrength * 100).rounded())))
                    .font(JH.Font.micro).foregroundStyle(.secondary)
                Toggle("목소리 또렷하게 (EQ)", isOn: $clarity).toggleStyle(.checkbox).font(JH.Font.caption)
                Toggle("말소리 크기 유지", isOn: $keepLevel).toggleStyle(.checkbox).font(JH.Font.caption)
                if model.productivityBusy {
                    ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                    Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
                } else {
                    Button("음성 정리 사본 만들기") { model.cleanVoice(options: VoiceCleanupOptions(strength: strength, clarity: clarity, keepLevel: keepLevel)) }
                        .buttonStyle(.jhTool).disabled(model.voiceCleanupProblem != nil || model.busyDocument)
                }
                if let problem = model.voiceCleanupProblem { Text(problem).font(JH.Font.micro).foregroundStyle(.secondary) }
                Text("배경음악과 효과음도 함께 줄어듭니다. 출력 전에 꼭 들어 보세요.").font(JH.Font.micro).foregroundStyle(.secondary)
            }
        }
    }
}
