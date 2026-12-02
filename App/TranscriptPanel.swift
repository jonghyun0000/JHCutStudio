import SwiftUI
import JHCutCore

/// Text-based editing: check sentences in the transcript and cut them (or keep only them) on every track.
struct TranscriptPanel: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var editWords = false
    @State private var mode: TranscriptCutMode = .removeSelected
    @State private var includePauses = true
    @State private var notice = ""

    var body: some View {
        let _ = uiLocale.identifier
        let sentences = model.transcriptSentences
        VStack(alignment: .leading, spacing: 8) {
            Text("대본 편집").font(JH.Font.sectionTitle).padding(.top, JH.Space.m)
            if sentences.isEmpty {
                Text("원문 자막이 없습니다. 자막 탭에서 자동 자막을 만들거나 SRT를 가져오면 대본으로 편집할 수 있습니다.")
                    .font(JH.Font.caption).foregroundStyle(.secondary).padding(.vertical, JH.Space.m)
            } else {
                Picker("선택 단위", selection: $editWords) {
                    Text("문장").tag(false)
                    Text("단어·구절").tag(true)
                }.pickerStyle(.segmented).controlSize(.small)
                if editWords {
                    TranscriptWordPanel(model: model, sentences: sentences)
                } else {
                    controls(sentences)
                    list(sentences)
                    footer(sentences)
                }
            }
        }
        .padding(.horizontal, JH.Space.m)
        .disabled(model.busyDocument)
        .onChange(of: model.project.sequence) { selection.formIntersection(Set(model.transcriptSentences.map(\.id))) }
    }

    @ViewBuilder private func controls(_ sentences: [TranscriptSentence]) -> some View {
        TextField("대본 검색", text: $query).textFieldStyle(.roundedBorder).font(JH.Font.label)
            .accessibilityLabel(Text("대본 검색"))
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6, alignment: .leading), GridItem(.flexible(), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            Button("검색 결과 선택") { select(TranscriptEditing.matches(query, in: sentences)) }.disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("군말 후보") { select(TranscriptEditing.fillerCandidates(in: sentences)) }
                .help(Text("‘음’, ‘어’처럼 군말만 있는 문장을 찾습니다. 재생해 확인하세요."))
            Button("반복 테이크 후보") { select(TranscriptEditing.retakeCandidates(in: sentences)) }
                .help(Text("곧바로 다시 말한 문장이나 말하다 멈춘 문장 중 앞쪽을 찾습니다."))
            Button("모두 선택") { selection = Set(sentences.map(\.id)) }
            Button("선택 해제") { selection = []; notice = "" }
        }.buttonStyle(.jhTool).font(JH.Font.micro)
        if !notice.isEmpty { Text(notice).font(JH.Font.micro).foregroundStyle(.secondary) }
        Picker("편집 방식", selection: $mode) {
            Text("선택 문장 삭제").tag(TranscriptCutMode.removeSelected)
            Text("선택 문장만 남기기").tag(TranscriptCutMode.keepSelected)
        }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
        if mode == .removeSelected {
            Toggle("문장 뒤 1초 이하 쉼도 함께 삭제", isOn: $includePauses).font(JH.Font.caption).toggleStyle(.checkbox)
        }
    }

    private func list(_ sentences: [TranscriptSentence]) -> some View {
        let fps = model.project.sequence.frameRate.fps
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(sentences) { sentence in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Toggle(isOn: Binding(get: { selection.contains(sentence.id) }, set: { on in
                            if on { selection.insert(sentence.id) } else { selection.remove(sentence.id) }
                        })) { EmptyView() }.toggleStyle(.checkbox).labelsHidden()
                            .accessibilityLabel(Text(sentence.text))
                        Button(timecode(sentence.start.seconds, fps: fps)) { model.seekToSentence(sentence) }
                            .buttonStyle(.borderless).font(JH.Font.numeric(10))
                            .help(Text("문장 위치로 이동"))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(sentence.text.isEmpty ? "…" : sentence.text).font(JH.Font.caption)
                                .foregroundStyle(selection.contains(sentence.id) ? Color.secondary : Color.primary)
                                .strikethrough(selection.contains(sentence.id) && mode == .removeSelected)
                                .fixedSize(horizontal: false, vertical: true)
                            if sentence.hidden || sentence.speaker != nil {
                                Text([sentence.speaker, sentence.hidden ? UIL10n.text("숨김") : nil].compactMap { $0 }.joined(separator: " · "))
                                    .font(JH.Font.micro).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }.padding(.vertical, 2)
        // A short minimum keeps the summary and the apply button on screen in a 13-inch window
        // (seen in the app at 1400×888: with 160 pt the button was cut off below the panel).
        }.frame(minHeight: 72, maxHeight: .infinity).layoutPriority(-1)
    }

    @ViewBuilder private func footer(_ sentences: [TranscriptSentence]) -> some View {
        let valid = selection.intersection(Set(sentences.map(\.id)))
        if !valid.isEmpty {
            switch model.transcriptPlan(selected: valid, mode: mode, includePauses: includePauses) {
            case .success(let plan):
                Text(UIL10n.format("ui.transcript.summary", valid.count, plan.removedDuration.seconds, plan.resultingDuration.seconds))
                    .font(JH.Font.caption)
                if !plan.shortenedSentenceIDs.isEmpty {
                    Text(UIL10n.format("ui.transcript.shortened", plan.shortenedSentenceIDs.count)).font(JH.Font.micro).foregroundStyle(.orange)
                }
                Button(UIL10n.text(mode == .removeSelected ? "선택한 문장 삭제 · 모든 트랙" : "선택한 문장만 남기기 · 모든 트랙")) {
                    if model.applyTranscriptCut(selected: valid, mode: mode, includePauses: includePauses) { selection = []; notice = "" }
                }
                .buttonStyle(.jhPrimary).disabled(plan.cuts.isEmpty)
                .help(Text("선택한 시간만큼 모든 트랙을 함께 자르고 뒤쪽을 당깁니다. 음악·다른 자막도 영향을 받습니다. 한 번의 실행취소로 복원할 수 있습니다."))
            case .failure(let failure):
                Text(failure.localizedDescription).font(JH.Font.micro).foregroundStyle(.orange)
            }
        }
        Text(UIL10n.format("ui.transcript.count", sentences.count)).font(JH.Font.micro).foregroundStyle(.secondary).padding(.bottom, JH.Space.s)
    }

    private func select(_ ids: [UUID]) {
        selection.formUnion(ids)
        notice = UIL10n.format("ui.transcript.candidates", ids.count)
    }
}

private struct TranscriptWordPanel: View {
    @ObservedObject var model: EditorModel
    let sentences: [TranscriptSentence]
    @State private var bySentence: [UUID: [TranscriptWord]] = [:]
    @State private var selection: Set<TranscriptWordID> = []
    @State private var mode: TranscriptCutMode = .removeSelected
    @State private var preview: Result<TranscriptCutPlan, Error>?
    @State private var plannedSelection: Set<TranscriptWordID> = []
    @State private var shortCandidate: ShortsCandidate?
    @State private var followSubject = false
    @State private var query = ""

    var body: some View {
        if bySentence.isEmpty {
            Text("이 대본에는 편집 가능한 단어 시간이 없습니다. 문장 모드에서 편집하거나 단어 시간이 있는 자막을 선택하세요.")
                .font(JH.Font.caption).foregroundStyle(.secondary)
                .onAppear(perform: loadWords)
                .onChange(of: model.asyncDocumentRevision) { loadWords() }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                TextField("대본 검색", text: $query)
                    .textFieldStyle(.roundedBorder).accessibilityLabel(Text("대본 검색"))
                Picker("편집 방식", selection: $mode) {
                    Text("선택 단어 삭제").tag(TranscriptCutMode.removeSelected)
                    Text("선택 단어만 남기기").tag(TranscriptCutMode.keepSelected)
                }.pickerStyle(.segmented).controlSize(.small)
                Text("연속 단어를 체크하면 구절로 선택됩니다. 편집은 모든 트랙에 적용됩니다.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if let shortCandidate {
                            ShortsBoundaryEditor(model: model, candidate: shortCandidate) { self.shortCandidate = $0 }
                            Toggle("피사체 따라가기 (자동 리프레임)", isOn: $followSubject)
                                .toggleStyle(.checkbox).font(JH.Font.caption)
                            Button("9:16 쇼츠 버전 만들기") {
                                if followSubject { model.createShortsFollowingSubject([shortCandidate]) }
                                else if model.createShorts([shortCandidate]) { self.shortCandidate = nil }
                            }.buttonStyle(.jhPrimary)
                        }
                        previewRanges
                        ForEach(sentences.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }) { sentence in
                            sentenceRow(sentence)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 72).layoutPriority(-1)
                footer
                if !selection.isEmpty && shortCandidate == nil {
                    Button("선택 구절로 쇼츠 후보 만들기") {
                        do { shortCandidate = try model.transcriptShortCandidate(selection) }
                        catch { model.error = UIL10n.message(error.localizedDescription) }
                    }.buttonStyle(.jhTool)
                }
            }
            .onChange(of: model.selectedClipID) {
                if shortCandidate?.clipID != model.selectedClipID { shortCandidate = nil }
            }
            .onChange(of: model.asyncDocumentRevision) { loadWords() }
            .onChange(of: selection) { shortCandidate = nil; updatePlan() }
            .onChange(of: mode) { updatePlan() }
        }
    }

    @ViewBuilder private func sentenceRow(_ sentence: TranscriptSentence) -> some View {
        let words = bySentence[sentence.id] ?? []
        Text(sentence.text).font(JH.Font.caption).fixedSize(horizontal: false, vertical: true)
        if words.isEmpty {
            Text("단어 시간 없음 · 문장 모드에서 편집")
                .font(JH.Font.micro).foregroundStyle(.secondary)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 66), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(words) { word in
                    Toggle(isOn: Binding(get: { selection.contains(word.id) }, set: { checked in
                        if checked { selection.insert(word.id) } else { selection.remove(word.id) }
                    })) {
                        Text(verbatim: word.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox).font(JH.Font.caption)
                    .accessibilityHint(Text(verbatim: timecode(word.start.seconds, fps: model.fps)))
                }
            }
        }
    }

    @ViewBuilder private var previewRanges: some View {
        if case .success(let plan)? = preview, !plan.cuts.isEmpty {
            DisclosureGroup("삭제 구간 확인 및 재생") {
                ForEach(plan.cuts.indices, id: \.self) { i in
                    let cut = plan.cuts[i]
                    Button {
                        model.playFromTranscriptCut(cut, plan: plan)
                    } label: {
                        Label("\(timecode(cut.start.seconds, fps: model.fps)) – \(timecode(cut.end.seconds, fps: model.fps))", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderless).font(JH.Font.numeric(10))
                    .help(Text("삭제 구간 직전부터 재생"))
                }
            }.font(JH.Font.caption)
        }
    }

    @ViewBuilder private var footer: some View {
        switch preview {
        case .success(let plan):
            Text(UIL10n.format("단어 %ld개 선택 · %.2f초 삭제 · 편집 후 %.2f초", selection.count, plan.removedDuration.seconds, plan.resultingDuration.seconds))
                .font(JH.Font.caption)
            if !plan.shortenedSentenceIDs.isEmpty {
                Text("일부가 잘리는 원문의 번역은 숨겨집니다. 편집 후 번역을 검토하세요.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
            }
            HStack {
                Button("선택 해제") { selection = [] }.buttonStyle(.jhTool)
                Button(UIL10n.text(mode == .removeSelected ? "선택 단어 삭제 · 모든 트랙" : "선택 단어만 남기기 · 모든 트랙")) {
                    if model.applyTranscriptWordPlan(plan, selectedCount: selection.count) {
                        selection = []; preview = nil
                    }
                }.buttonStyle(.jhPrimary).disabled(plan.cuts.isEmpty || plan.mode != mode || plannedSelection != selection)
            }
        case .failure(let failure):
            Text(UIL10n.message(failure.localizedDescription)).font(JH.Font.micro).foregroundStyle(.orange)
            Button("선택 해제") { selection = [] }.buttonStyle(.jhTool)
        case nil:
            EmptyView()
        }
    }

    private func loadWords() {
        shortCandidate = nil
        selection = []
        preview = nil
        bySentence = Dictionary(grouping: TranscriptEditing.words(in: model.project), by: { $0.id.sentenceID })
    }

    private func updatePlan() {
        plannedSelection = selection
        preview = selection.isEmpty ? nil : model.transcriptWordPlan(selected: selection, mode: mode)
    }
}
