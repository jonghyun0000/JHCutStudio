import SwiftUI
import Combine
import JHCutCore

/// Video scopes of the previewed frame at the playhead: waveform, RGB parade, vectorscope, histogram.
struct ScopeTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @ObservedObject var clock: PlaybackClock
    @State private var kind = 0

    init(model: EditorModel) { self.model = model; self.clock = model.playbackClock }

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Picker("스코프 종류", selection: $kind) {
                Text("파형").tag(0); Text("RGB").tag(1); Text("벡터").tag(2); Text("히스토그램").tag(3)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(Color.black)
                if let analysis = model.scopeAnalysis { scope(analysis) } else { Text("미리보기 프레임이 준비되면 표시됩니다.").font(JH.Font.micro).foregroundStyle(.secondary) }
            }
            .frame(height: kind == 2 ? 200 : 140)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilitySummary))
            if let analysis = model.scopeAnalysis {
                Text(UIL10n.format("ui.scope.summary", analysis.meanLuma * 100, analysis.clippedHighlights * 100, analysis.crushedShadows * 100))
                    .font(JH.Font.micro).foregroundStyle(analysis.clippedHighlights > 0.02 || analysis.crushedShadows > 0.02 ? Color.orange : Color.secondary)
            }
            HStack {
                Button("새로 고침") { model.refreshScopes() }.buttonStyle(.jhTool)
                Text("멈춘 화면에서 자동으로 바뀝니다").font(JH.Font.micro).foregroundStyle(.secondary)
            }
        }
        .onAppear { model.refreshScopes() }
        .onDisappear { model.scopeTask?.cancel() }
        .onChange(of: model.playing) { _, playing in if !playing { model.refreshScopes() } }
        .onChange(of: model.isBuilding) { _, building in if !building { model.refreshScopes() } }
        .onReceive(clock.$seconds.debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in if !model.playing { model.refreshScopes() } }
    }

    private var accessibilitySummary: String {
        guard let a = model.scopeAnalysis else { return UIL10n.text("스코프 없음") }
        return UIL10n.format("ui.scope.summary", a.meanLuma * 100, a.clippedHighlights * 100, a.crushedShadows * 100)
    }

    @ViewBuilder private func scope(_ analysis: ScopeAnalysis) -> some View {
        switch kind {
        case 0:
            levels(image: ColorScopes.densityImage(analysis.waveform, width: analysis.columns, height: 256, color: (0.55, 1, 0.6)))
        case 1:
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { channel in
                    levels(image: ColorScopes.densityImage(analysis.parade[channel], width: analysis.columns, height: 256,
                                                           color: channel == 0 ? (1, 0.35, 0.35) : channel == 1 ? (0.4, 1, 0.45) : (0.45, 0.6, 1)))
                }
            }
        case 2:
            ZStack {
                if let image = ColorScopes.vectorImage(analysis) { Image(decorative: image, scale: 1).resizable().interpolation(.medium).aspectRatio(1, contentMode: .fit) }
                vectorGraticule.aspectRatio(1, contentMode: .fit)
            }.padding(6)
        default:
            histogram(analysis).padding(6)
        }
    }

    private func levels(image: CGImage?) -> some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable().interpolation(.medium) }
            GeometryReader { geometry in
                Path { path in
                    for level in [0.0, 0.25, 0.5, 0.75, 1.0] {
                        let y = geometry.size.height * (1 - level)
                        path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                    }
                }.stroke(Color.white.opacity(0.18), lineWidth: 0.5)
            }
        }.padding(4)
    }

    /// Circle at 75 % saturation and the skin-tone line (about 123° in Cb/Cr).
    private var vectorGraticule: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height), centre = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            Path { path in
                path.addEllipse(in: CGRect(x: centre.x - size * 0.375, y: centre.y - size * 0.375, width: size * 0.75, height: size * 0.75))
                path.move(to: CGPoint(x: centre.x - size / 2, y: centre.y)); path.addLine(to: CGPoint(x: centre.x + size / 2, y: centre.y))
                path.move(to: CGPoint(x: centre.x, y: centre.y - size / 2)); path.addLine(to: CGPoint(x: centre.x, y: centre.y + size / 2))
                let angle = 123.0 * .pi / 180
                path.move(to: centre); path.addLine(to: CGPoint(x: centre.x + cos(angle) * size / 2, y: centre.y - sin(angle) * size / 2))
            }.stroke(Color.white.opacity(0.22), lineWidth: 0.6)
        }
    }

    private func histogram(_ analysis: ScopeAnalysis) -> some View {
        Canvas { context, size in
            let colors: [Color] = [.red, .green, .blue, .white]
            for channel in [3, 0, 1, 2] {
                let bins = analysis.histograms[channel]
                let peak = Double(bins.dropFirst().dropLast().max() ?? 1)
                guard peak > 0 else { continue }
                var path = Path(); path.move(to: CGPoint(x: 0, y: size.height))
                for (i, value) in bins.enumerated() {
                    let x = size.width * Double(i) / 255, y = size.height * (1 - min(1, Double(value) / peak))
                    path.addLine(to: CGPoint(x: x, y: y))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height)); path.closeSubpath()
                context.fill(path, with: .color(colors[channel].opacity(channel == 3 ? 0.25 : 0.35)))
            }
        }
    }
}
