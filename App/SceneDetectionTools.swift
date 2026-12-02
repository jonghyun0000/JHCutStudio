import SwiftUI
import JHCutCore

/// Inspector section: find shot changes in the selected video and split or mark them.
struct SceneDetectionTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel

    var body: some View {
        let _ = uiLocale.identifier
        let points = model.sceneSplitPoints
        VStack(alignment: .leading, spacing: 8) {
            Text("영상의 장면이 바뀌는 곳(컷·페이드)을 찾습니다. 원본은 읽기만 하며, 나누기 전까지 아무것도 바뀌지 않습니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            Text(UIL10n.format("ui.scene.sensitivity", Int(model.sceneSensitivity * 100))).font(JH.Font.caption)
            Slider(value: $model.sceneSensitivity.snapped(0.05), in: 0...1)
                .accessibilityLabel(Text("장면 감지 민감도"))
            Text("높이면 비슷한 장면 사이의 약한 전환도 찾고, 카메라를 크게 움직인 곳도 후보가 될 수 있습니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                Button(UIL10n.text(model.sceneAnalysisCoversSelection ? "다시 찾기" : "장면 전환 찾기")) { model.analyzeScenes() }
                    .buttonStyle(.jhTool).disabled(model.busyDocument)
            }
            if model.sceneAnalysisCoversSelection || !points.isEmpty {
                if points.isEmpty {
                    Text("이 클립 안에서는 장면 전환을 찾지 못했습니다. 민감도를 높여 다시 찾을 수 있습니다.").font(JH.Font.caption)
                } else {
                    let chosen = points.filter { model.selectedSceneCutIDs.contains($0.id) }
                    Text(UIL10n.format("ui.scene.summary", points.count, chosen.count)).font(JH.Font.caption)
                    HStack {
                        Button("모두 선택") { model.selectedSceneCutIDs.formUnion(points.map(\.id)) }
                        Button("선택 해제") { model.selectedSceneCutIDs.subtract(points.map(\.id)) }
                    }.buttonStyle(.jhTool).font(JH.Font.micro)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(points) { point in
                                HStack(spacing: 6) {
                                    Toggle(isOn: Binding(get: { model.selectedSceneCutIDs.contains(point.id) }, set: { on in
                                        if on { model.selectedSceneCutIDs.insert(point.id) } else { model.selectedSceneCutIDs.remove(point.id) }
                                    })) { EmptyView() }.toggleStyle(.checkbox).labelsHidden()
                                        .accessibilityLabel(Text(timecode(point.timelineTime.seconds, fps: model.frameRate.fps)))
                                    Button(timecode(point.timelineTime.seconds, fps: model.frameRate.fps)) { model.seek(point.timelineTime.seconds) }
                                        .buttonStyle(.borderless).font(JH.Font.numeric(10))
                                    Text(UIL10n.text(point.kind == .cut ? "컷" : "점진 전환")).font(JH.Font.micro).foregroundStyle(.secondary)
                                    Text(UIL10n.format("ui.scene.strength", Int(point.score * 100))).font(JH.Font.micro).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }.frame(maxHeight: 150)
                    HStack {
                        Button("선택 위치에서 나누기") { model.splitAtSelectedScenes() }.disabled(chosen.isEmpty)
                        Button("마커로 추가") { model.addSceneMarkers() }.disabled(chosen.isEmpty)
                    }.buttonStyle(.jhTool)
                    Text("나누기와 마커 추가는 각각 한 번의 실행취소로 되돌릴 수 있습니다. 클립을 나눈 뒤에도 같은 분석으로 남은 조각을 나눌 수 있습니다.")
                        .font(JH.Font.micro).foregroundStyle(.secondary)
                }
            }
        }
    }
}
