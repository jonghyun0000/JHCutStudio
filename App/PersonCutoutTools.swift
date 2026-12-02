import SwiftUI
import JHCutCore

/// Inspector section: keep only the people in a video clip (a transparent copy; one Undo restores the clip).
struct PersonCutoutTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @State private var quality = PersonMatteQuality.accurate

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Text("Apple의 온디바이스 인물 인식으로 사람만 남긴 투명 사본을 만들어 이 클립에 씁니다. 아래 트랙의 영상·사진이 새 배경이 되고, 아무것도 없으면 검은 배경입니다. 원본 파일은 바뀌지 않고 한 번의 실행취소로 돌아갑니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            Picker("인식 품질", selection: $quality) {
                Text("정밀 (느림)").tag(PersonMatteQuality.accurate)
                Text("보통 (빠름)").tag(PersonMatteQuality.balanced)
            }.font(JH.Font.caption)
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                Button("인물만 남기기") { model.cutOutPerson(quality: quality) }
                    .buttonStyle(.jhTool).disabled(model.personCutoutProblem != nil || model.busyDocument)
            }
            if let problem = model.personCutoutProblem { Text(problem).font(JH.Font.micro).foregroundStyle(.secondary) }
            Text("머리카락 끝이나 빠른 움직임에서 경계가 흔들릴 수 있고, 주인공보다 훨씬 작게 보이는 사람은 지워질 수 있습니다. 출력 전에 꼭 확인하세요.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
        }
    }
}
