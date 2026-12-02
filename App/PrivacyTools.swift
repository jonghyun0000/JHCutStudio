import SwiftUI
import JHCutCore

/// Inspector section: hide faces or chosen areas with a mosaic, blur or black box that follows them.
struct PrivacyTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    let clip: Clip
    let asset: MediaAsset

    var body: some View {
        let _ = uiLocale.identifier
        let masks = clip.privacyMasks ?? []
        VStack(alignment: .leading, spacing: 8) {
            Text("지나가는 사람의 얼굴이나 번호판처럼 보이면 안 되는 곳을 모자이크·흐림·검은 가림으로 가립니다. 원본 영상은 바뀌지 않습니다.")
                .font(JH.Font.micro).foregroundStyle(.secondary)
            if model.productivityBusy {
                ProgressView(); Text(UIL10n.message(model.productivityStatus)).font(JH.Font.micro)
                Button("분석 취소") { model.cancelProductivity() }.buttonStyle(.jhTool)
            } else {
                HStack {
                    if asset.kind == .video { Button("얼굴 찾아 가리기") { model.findFacesForPrivacy() } }
                    Button("가릴 영역 추가") { model.addPrivacyRegion() }
                }.buttonStyle(.jhTool).disabled(model.busyDocument)
            }
            ForEach(masks) { mask in PrivacyMaskRow(model: model, mask: mask, canTrack: asset.kind == .video) }
            if !masks.isEmpty {
                Text("얼굴은 사람마다 따로 가려집니다. 보여도 되는 사람은 체크를 끄세요. 모든 변경은 한 번의 실행취소로 되돌릴 수 있습니다. 자동으로 찾은 얼굴은 놓친 곳이 있을 수 있으니 출력 전에 재생해 확인하세요.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PrivacyMaskRow: View {
    @ObservedObject var model: EditorModel
    let mask: PrivacyMask
    let canTrack: Bool
    @State private var strength = 0.6
    @State private var centerX = 0.5
    @State private var centerY = 0.5
    @State private var width = 0.3
    @State private var height = 0.2

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(isOn: Binding(get: { mask.enabled }, set: { on in var copy = mask; copy.enabled = on; model.updatePrivacyMask(copy) })) {
                    Text(mask.name).font(JH.Font.caption)
                }.toggleStyle(.checkbox)
                Spacer()
                if let span = mask.span, mask.regions.count > 1 {
                    Text(UIL10n.format("ui.privacy.span", span.upperBound - span.lowerBound)).font(JH.Font.micro).foregroundStyle(.secondary)
                }
                Button(role: .destructive) { model.removePrivacyMask(mask.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel(Text("가림 영역 지우기"))
            }
            Picker("가림 방식", selection: Binding(get: { mask.effect }, set: { value in var copy = mask; copy.effect = value; model.updatePrivacyMask(copy) })) {
                ForEach(PrivacyEffect.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
            Picker("모양", selection: Binding(get: { mask.shape }, set: { value in var copy = mask; copy.shape = value; model.updatePrivacyMask(copy) })) {
                ForEach(ShapeMaskKind.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
            if mask.effect != .solid {
                Slider(value: $strength, in: 0...1) { editing in
                    if !editing, abs(strength - mask.strength) > 0.001 { var copy = mask; copy.strength = strength; model.updatePrivacyMask(copy) }
                }.accessibilityLabel(Text("가림 강도"))
            }
            if mask.regions.count == 1 {
                Group {
                    slider("가로 위치", $centerX, -0.2...1.2); slider("세로 위치", $centerY, -0.2...1.2)
                    slider("너비", $width, 0.02...1.5); slider("높이", $height, 0.02...1.5)
                }
                HStack {
                    Button("위치·크기 적용") {
                        var copy = mask
                        copy.regions[0] = PrivacyRegion(time: mask.regions[0].time, centerX: centerX, centerY: centerY, width: width, height: height)
                        model.updatePrivacyMask(copy)
                    }
                    if canTrack { Button("재생 위치부터 따라가기") { model.trackPrivacyMask(mask.id) }.help(Text("재생 위치의 영역을 앞뒤로 따라가며 움직이게 합니다")) }
                }.buttonStyle(.jhTool).font(JH.Font.micro)
            }
        }
        .padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
        .onAppear(perform: load)
        .onChange(of: mask) { load() }
    }

    private func load() {
        strength = mask.strength
        if let region = mask.regions.first { centerX = region.centerX; centerY = region.centerY; width = region.width; height = region.height }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(UIL10n.text(name)).font(JH.Font.micro).frame(width: 64, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(Text(UIL10n.text(name)))
        }
    }
}
