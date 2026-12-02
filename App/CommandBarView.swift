import SwiftUI
import JHCutCore

/// “Tell the editor what to do”: type a request, review the steps it understood, then apply them as one Undo.
struct CommandBarView: View {
    @Environment(\.locale) private var uiLocale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: EditorModel
    @State private var request = ""
    @State private var interpretation: NLInterpretation?
    @State private var pending: Task<Void, Never>?
    @State private var workflow: Workflow?

    private enum Workflow: String, CaseIterable {
        case automatic = "원클릭 자동 편집"
        case transcript = "대본 편집"
        case shorts = "쇼츠 후보 찾기"

        static func match(_ text: String) -> Self? {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "원클릭 자동 편집", "자동 편집", "one-click auto edit", "auto edit", "一键自动剪辑": return .automatic
            case "대본 편집", "단어 편집", "edit transcript", "transcript editing", "文稿编辑": return .transcript
            case "쇼츠 만들기", "make shorts", "create shorts", "查找短视频候选", "制作短视频": return .shorts
            default: return nil
            }
        }
    }
    @FocusState private var focused: Bool
    private let examples = ["앞 3초 잘라줘", "1분 10초부터 1분 20초까지 지워", "배경음악 볼륨 30%로", "끝에 2초 페이드아웃", "군말 지워줘", "5초에 '구독 부탁드려요' 자막 넣어줘"]

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(UIL10n.text("말로 편집하기")).font(JH.Font.sectionTitle)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .jhIconLabel("닫기", hint: "Esc")
                    .keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField(UIL10n.text("예: 앞 3초 잘라줘 그리고 배경음악 볼륨 30%로"), text: Binding(get: { request }, set: { if $0 != request { setRequest($0) } }))
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { interpret() }
                    .disabled(model.busyDocument)
                    .accessibilityLabel(Text(UIL10n.text("편집 요청")))
                Button(UIL10n.text("해석")) { interpret() }.buttonStyle(.jhTool).disabled(model.busyDocument || pending != nil || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text(UIL10n.text(OnDeviceCommandModel.isAvailable
                             ? "자주 쓰는 표현은 규칙으로, 그 밖의 문장은 이 Mac의 Apple 온디바이스 모델로 이해합니다. 숫자는 입력한 그대로만 씁니다."
                             : "규칙으로 이해할 수 있는 표현만 처리합니다. Apple Intelligence를 켠 macOS 26 이상에서는 더 자유로운 문장도 이해합니다."))
                .font(JH.Font.micro).foregroundStyle(.secondary)
            if pending != nil { ProgressView().controlSize(.small) }
            HStack {
                ForEach(Workflow.allCases, id: \.self) { item in
                    Button(UIL10n.text(item.rawValue)) {
                        setRequest(UIL10n.text(item.rawValue))
                        workflow = item
                    }.buttonStyle(.jhTool)
                }
            }.disabled(model.busyDocument)
            if let workflow {
                ScrollView {
                    Group {
                        switch workflow {
                        case .automatic: AutoEditCard(model: model)
                        case .transcript: TranscriptPanel(model: model)
                        case .shorts: ShortsTools(model: model)
                        }
                    }.id(model.selectedClipID)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }.frame(height: 245)
            }
            if let interpretation {
                if let plan = interpretation.plan {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(UIL10n.text("이렇게 편집합니다")).font(JH.Font.label.weight(.semibold))
                        ForEach(Array(plan.summaries.enumerated()), id: \.offset) { index, summary in
                            Text("\(index + 1). " + model.describe(summary)).font(JH.Font.caption).fixedSize(horizontal: false, vertical: true)
                        }
                        if !interpretation.modelClauses.isEmpty {
                            Text(UIL10n.format("ui.nl.model.used", interpretation.modelClauses.joined(separator: " · ")))
                                .font(JH.Font.micro).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Text(UIL10n.text(plan.sequence == nil ? "문서는 바뀌지 않습니다." : "명령은 적힌 순서대로 적용되며, 한 번의 실행취소로 모두 되돌릴 수 있습니다."))
                            .font(JH.Font.micro).foregroundStyle(.secondary)
                        HStack {
                            Button(UIL10n.text("적용")) {
                                if model.applyCommand(interpretation) { self.interpretation = nil; request = "" }
                            }.buttonStyle(.jhPrimary).keyboardShortcut(.defaultAction).disabled(model.busyDocument)
                            Button(UIL10n.text("취소")) { self.interpretation = nil }.buttonStyle(.jhTool)
                        }
                    }
                } else if let failure = interpretation.failure {
                    Text(failure).font(JH.Font.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            Text(UIL10n.text("예시")).font(JH.Font.micro).foregroundStyle(.secondary)
            FlowExamples(examples: examples.map { UIL10n.text($0) }) { example in setRequest(example); interpret() }
                .disabled(model.busyDocument)
        }
        .padding(JH.Space.l)
        .frame(width: 420)
        .defaultFocus($focused, true)
        .task {
            await Task.yield()
            focused = true
        }
        .onDisappear { pending?.cancel() }
        .onChange(of: model.commandTarget) { _, _ in
            pending?.cancel()
            pending = nil
            interpretation = nil
        }
    }

    private func setRequest(_ value: String) {
        pending?.cancel()
        pending = nil
        interpretation = nil
        workflow = nil
        request = value
    }

    private func interpret() {
        let text = request
        guard !model.busyDocument, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        setRequest(text)
        if let tool = Workflow.match(text) { workflow = tool; return }
        pending = Task { @MainActor in
            let result = await model.interpretCommand(text)
            guard !Task.isCancelled else { return }
            interpretation = result
            pending = nil
        }
    }
}

/// Example requests as small buttons that wrap onto several lines.
private struct FlowExamples: View {
    let examples: [String]
    let pick: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(stride(from: 0, to: examples.count, by: 2)), id: \.self) { index in
                HStack(spacing: 4) {
                    ForEach(examples[index..<min(examples.count, index + 2)], id: \.self) { example in
                        Button(example) { pick(example) }.buttonStyle(.jhTool).font(JH.Font.micro)
                    }
                }
            }
        }
    }
}
