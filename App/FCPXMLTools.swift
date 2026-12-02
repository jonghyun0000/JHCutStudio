import SwiftUI
import JHCutCore

/// Project panel: write the sequence as FCPXML and show plainly what did not come along.
struct FCPXMLTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel

    static func title(_ feature: FCPXMLLoss.Feature) -> String {
        switch feature {
        case .privacyMask: return UIL10n.text("얼굴·영역 가리기")
        case .colorAdjustment: return UIL10n.text("색 보정")
        case .lut: return UIL10n.text("LUT·색 맞추기")
        case .crop: return UIL10n.text("크롭")
        case .chromaKey: return UIL10n.text("크로마키")
        case .shapeMask: return UIL10n.text("도형 마스크")
        case .stabilization: return UIL10n.text("손떨림 보정")
        case .transition: return UIL10n.text("전환 효과")
        case .keyframes: return UIL10n.text("키프레임·자동 리프레임")
        case .fade: return UIL10n.text("화면 페이드")
        case .audioFade: return UIL10n.text("소리 페이드")
        case .ducking: return UIL10n.text("음악 자동 줄이기")
        case .blendMode: return UIL10n.text("혼합 모드")
        case .titleAnimation: return UIL10n.text("글자 애니메이션")
        case .titleStyle: return UIL10n.text("글자 배경·그림자")
        }
    }

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: JH.Space.s) {
            Text("컷, 속도, 위치·크기, 음량, 자막, 마커를 Final Cut Pro용 파일로 저장합니다. 영상 파일은 복사하지 않고 지금 위치를 가리킵니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            Button("FCPXML로 내보내기…") { model.exportFCPXML() }.buttonStyle(.jhTool).disabled(model.busyDocument)
            if let result = model.fcpxmlResult {
                Text(UIL10n.format("ui.fcpxml.clips", result.clipCount)).font(JH.Font.caption)
                if result.losses.contains(where: { $0.feature == .privacyMask }) {
                    Text("주의: 가린 얼굴·영역은 이 파일에 들어가지 않아 다른 편집기에서는 그대로 보입니다.")
                        .font(JH.Font.caption).foregroundStyle(.orange)
                }
                if !result.missingFiles.isEmpty {
                    Text(UIL10n.format("ui.fcpxml.missing", result.missingFiles.joined(separator: ", "))).font(JH.Font.micro).foregroundStyle(.orange)
                }
                if !result.losses.isEmpty {
                    Text("다른 편집기로 넘어가지 않는 항목").font(JH.Font.caption)
                    ForEach(result.losses) { loss in
                        Text(UIL10n.format("ui.fcpxml.loss", Self.title(loss.feature), loss.clipNames.count)).font(JH.Font.micro).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Final Cut Pro·DaVinci Resolve에서 직접 열어 본 확인은 아직 하지 못했습니다. 처음 쓸 때는 결과를 확인하세요.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
        }
    }
}
