import SwiftUI
import AppKit
import JHCutCore

struct AudioTools: View {
    @ObservedObject var model: EditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button("선택 구간 오디오 분석") { model.analyzeSound() }.disabled(model.selectedSound == nil || model.busyDocument)
            if let (track, _, asset) = model.selectedSound, asset.kind == .video, track.kind != .audio {
                Button("영상에서 오디오 분리") { model.separateSelectedAudio() }.disabled(model.busyDocument)
            }
            DisclosureGroup("배경음 자동 감쇠") {
                Slider(value: $model.duckingDB, in: -30...0)
                Text(String(format: "대사 중 %.0fdB", model.duckingDB)).font(JH.Font.micro)
                Text(String(format: "복귀 시간 %.1f초", model.duckingRelease)).font(JH.Font.micro)
                Slider(value: $model.duckingRelease, in: 0.1...2)
                Button("선택한 배경음에 적용") { model.duckSelectedMusic() }.disabled(model.selectedSound == nil || model.busyDocument)
                Button("자동 감쇠 해제") { model.removeDucking() }.disabled(model.selected?.1.ducking == nil)
                Text("자막 구간 기준 · 대사 편집 후 다시 적용하세요.").font(JH.Font.micro)
            }
            SilenceRemovalTools(model: model)
            VoiceCleanupTools(model: model)
            BeatTools(model: model)
            if let result = model.audioResult, model.analysisMatchesSelection {
                Text("피크 \(decibels(result.peakDBFS)) · RMS \(decibels(result.rmsDBFS)) dBFS").font(JH.Font.numeric(10))
                Text("원본 \(Int(result.sampleRate))Hz · \(result.channelCount)채널 · 클리핑 경계 샘플 \(result.clippingSampleCount)개").font(JH.Font.micro).foregroundStyle(.secondary)
                Button(result.normalizationBoostLimited ? "피크 증폭 · +12dB 상한 적용" : "피크 -1dBFS에 맞추기") { model.normalizePeak() }.disabled(result.normalizationGain == nil || model.busyDocument)
                Text("최대 증폭 +12dB. 원본 분석이며 믹스 전체의 LUFS 측정은 아닙니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                DisclosureGroup("무음 후보 \(result.silenceRegions.count)개 · 클릭하여 이동") {
                    ForEach(Array(result.silenceRegions.prefix(100).enumerated()), id: \.offset) { _, region in
                        Button(String(format: "원본 %.2f초 · %.2f초 길이", region.start.seconds, region.duration.seconds)) { model.seekSilence(region) }.font(JH.Font.caption).buttonStyle(.borderless)
                    }
                    if result.silenceRegions.count > 100 { Text("처음 100개 표시 · 분석 범위를 좁혀 확인하세요.").font(.caption2) }
                }.font(JH.Font.caption)
            }
        }.buttonStyle(.jhTool).font(JH.Font.label)
    }
    private func decibels(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "−∞" }
}

struct SilenceRemovalTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup("무음 제거") {
            VStack(alignment: .leading, spacing: 8) {
                Text("선택 클립의 낮은 음량 구간을 찾습니다. 조용한 말소리도 후보가 될 수 있으므로 재생해 확인하세요.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
                Text(UIL10n.format("ui.silence.threshold", model.silenceThresholdDBFS)).font(JH.Font.caption)
                Slider(value: $model.silenceThresholdDBFS.snapped(1), in: -60 ... -25)
                    .accessibilityLabel(Text("무음 기준 음량"))
                    .onChange(of: model.silenceThresholdDBFS) { model.selectedSilenceCutIDs = [] }
                Text(UIL10n.format("ui.silence.minimum", model.silenceMinimumDuration)).font(JH.Font.caption)
                Slider(value: $model.silenceMinimumDuration.snapped(0.1), in: 0.3 ... 3)
                    .accessibilityLabel(Text("최소 무음 길이"))
                    .onChange(of: model.silenceMinimumDuration) { model.selectedSilenceCutIDs = [] }
                Text(UIL10n.format("ui.silence.padding", model.silencePadding)).font(JH.Font.caption)
                Slider(value: $model.silencePadding.snapped(0.05), in: 0 ... 0.5)
                    .accessibilityLabel(Text("무음 양끝 보존 여백"))
                    .onChange(of: model.silencePadding) { model.selectedSilenceCutIDs = [] }
                Button("무음 삭제 후보 분석") { model.analyzeSilences() }
                    .disabled(model.selectedSound == nil || model.selectedClipIDs.count > 1)
                DisclosureGroup("배경음 비교") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("말이나 음악이 없는 배경음의 시작에 재생 위치를 놓으세요. 뒤의 원본 1초와 소리가 비슷한 구간을 찾으며 자막 구간은 보호합니다.")
                            .font(JH.Font.micro).foregroundStyle(.secondary)
                        Text("배경음 비교는 위의 무음 기준 음량 대신 선택한 배경음을 사용합니다.")
                            .font(JH.Font.micro).foregroundStyle(.secondary)
                        Button("재생 위치의 배경음으로 후보 찾기") { model.analyzeRoomTonePauses() }
                            .disabled(model.selectedSound == nil || model.selectedClipIDs.count > 1)
                    }
                }
                if model.silenceAnalysisIsCurrent, let info = model.audioResult?.roomTone {
                    Text(UIL10n.format("ui.silence.roomtone.result", info.levelDBFS, info.referenceStart.seconds))
                        .font(JH.Font.caption)
                }
                if let issue = model.silenceRemovalIssue { Text(issue).font(JH.Font.micro).foregroundStyle(.orange) }
                if let plan = model.silenceRemovalPlan {
                    if plan.cuts.isEmpty {
                        Text("현재 기준과 여백으로 삭제할 무음이 없습니다.").font(JH.Font.caption)
                    } else {
                        let chosen = plan.cuts.filter { model.selectedSilenceCutIDs.contains($0.id) }
                        Text(UIL10n.format("ui.silence.summary", chosen.count,
                                          chosen.reduce(0.0) { $0 + $1.duration.seconds })).font(JH.Font.caption)
                        HStack {
                            Button("모두 선택") { model.selectAllSilenceCuts() }
                            Button("선택 해제") { model.selectedSilenceCutIDs = [] }
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(plan.cuts) { cut in
                                    HStack {
                                        Toggle(isOn: Binding(get: { model.selectedSilenceCutIDs.contains(cut.id) }, set: { selected in
                                            if selected { model.selectedSilenceCutIDs.insert(cut.id) }
                                            else { model.selectedSilenceCutIDs.remove(cut.id) }
                                        })) {
                                            Text(UIL10n.format("ui.silence.cut", cut.timelineStart.seconds,
                                                              cut.timelineEnd.seconds, cut.duration.seconds))
                                        }.toggleStyle(.checkbox)
                                        Button("이동") { model.seekSilenceCut(cut.id) }
                                            .help(Text("삭제 구간 직전으로 이동합니다. 재생하여 확인하세요."))
                                    }.font(JH.Font.micro)
                                }
                            }
                        }.frame(maxHeight: 170)
                        Text("선택 구간의 모든 트랙을 함께 자르고 뒤쪽을 당깁니다. 다른 대사·음악·자막도 영향을 받습니다. 한 번의 실행취소로 복원할 수 있습니다.")
                            .font(JH.Font.micro).foregroundStyle(.secondary)
                        Button("선택한 무음 제거 · 모든 트랙") { model.applySilenceRemoval() }
                            .disabled(chosen.isEmpty)
                    }
                } else if model.audioResult != nil {
                    Text("클립이나 설정이 바뀌면 무음 후보를 다시 분석하세요.").font(JH.Font.micro).foregroundStyle(.secondary)
                }
            }.disabled(model.busyDocument)
        }
    }
}

struct SpeechTools: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    var body: some View {
        let _ = uiLocale.identifier // Re-evaluate dynamic String lookups when the in-app language changes.
        VStack(alignment: .leading, spacing: 8) {
            Text("다국어 자동 자막·번역").font(JH.Font.label.weight(.semibold))
            Toggle("영상 가져오면 자동 자막 생성", isOn: $model.autoCaptionImportedVideos).disabled(model.busyDocument)
            Toggle("자막 생성 후 자동 번역", isOn: $model.translateAfterTranscription).disabled(model.busyDocument)
            if !model.detectedSpeechLanguages.isEmpty { Text(UIL10n.format("ui.speech.detected", UIL10n.trackName(model.detectedSpeechLanguages))).font(JH.Font.micro) }
            Text(UIL10n.message(model.transcriptionStatus)).font(JH.Font.micro).foregroundStyle(.secondary)
            if !model.selectedSpeechClips.isEmpty {
                Text(UIL10n.format("ui.speech.count", model.selectedSpeechClips.count)).font(JH.Font.caption)
                ForEach(model.selectedSpeechClips.prefix(4), id: \.1.id) { entry in
                    Text(entry.1.name).font(JH.Font.micro).lineLimit(1).foregroundStyle(.secondary)
                }
            }
            Picker("자막 스타일", selection: $model.transcriptionPresetID) {
                ForEach(model.allTitlePresets) { preset in Text(UIL10n.text(preset.name)).tag(preset.id) }
            }.disabled(model.busyDocument)
            Picker("인식 엔진", selection: Binding(get: { model.speechModelID }, set: { model.chooseSpeechEngine($0) })) {
                Text("Apple 음성 인식 · 기기 내장 · 단어 시간").tag("system")
                Text("Whisper base · 빠르게").tag("base")
                Text("Whisper small · 품질 비교용").tag("small")
            }.disabled(model.busyDocument)
            if model.usesSystemSpeech && model.systemSpeechStatus == .needsDownload {
                Button("Apple 음성 모델 내려받기…") { model.installSystemSpeechLanguage() }.disabled(model.busyDocument)
            }
            if model.usesSystemSpeech && model.speechOptions.language == "auto" {
                Text(UIL10n.text("Apple 음성 인식은 언어를 직접 정합니다. 자동 감지 대신 시스템 언어를 사용합니다. 음성 인식 설정에서 바꿀 수 있습니다.")).font(JH.Font.micro).foregroundStyle(.secondary)
            }
            Toggle("기존 자동 자막 교체 · 직접 고친 문구 보존", isOn: $model.replaceAutomaticCaptions).disabled(model.busyDocument)
            if !model.usesSystemSpeech {
            Toggle("긴 영상 이어하기 · 5분 구간마다 저장", isOn: $model.useSpeechCheckpoints).disabled(model.busyDocument)
            Toggle("말소리 분석으로 인식 구간 줄이기", isOn: $model.skipNonSpeech).disabled(model.busyDocument)
            }
            if model.skipNonSpeech && !model.usesSystemSpeech {
                Picker("인식 구간 정책", selection: $model.voiceActivityPolicy) {
                    ForEach(VoiceActivityPolicy.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0) }
                }.disabled(model.busyDocument)
                Text(UIL10n.text(model.voiceActivityPolicy.detail)).font(JH.Font.micro).foregroundStyle(.secondary)
            }
            VoiceActivityRow(model: model)
            if !model.selectedCheckpointRecords.isEmpty {
                let done = model.selectedClipCheckpoints.reduce(0) { $0 + $1.completedWindows }
                let total = model.selectedClipCheckpoints.reduce(0) { $0 + $1.totalWindows }
                if total > 0 { Text(UIL10n.format("현재 원본·설정으로 재사용 가능 · %ld/%ld구간", done, total)).font(JH.Font.micro) }
                else { Text(UIL10n.format("보관된 인식 기록 %ld개 · 현재 원본·설정의 재사용 확인 전", model.selectedCheckpointRecords.count)).font(JH.Font.micro) }
                HStack {
                    Button("체크포인트 삭제") { model.deleteSelectedCheckpoints() }
                    Button("오래된 기록 정리") { model.cleanInactiveCheckpoints() }
                    Button("처음부터 다시 인식") { model.restartTranscriptionFromScratch() }.disabled(!model.transcriptionReady)
                }.disabled(model.busyDocument)
            }
            DisclosureGroup("음성 인식 설정") {
                Picker("언어", selection: $model.speechOptions.language) {
                    Text("한국어").tag("ko"); Text("영어").tag("en"); Text("일본어").tag("ja"); Text("자동 감지").tag("auto")
                }
                Picker("대사 채널", selection: $model.speechOptions.channel) {
                    Text("자동 · 채널 조합").tag(-1)
                    ForEach(0..<32) { Text(UIL10n.format("채널 %ld", $0 + 1)).tag($0) }
                }
                Toggle("정확도 우선 탐색", isOn: $model.speechOptions.accurate)
                Toggle("혼합 언어 구간 확인·보정", isOn: $model.speechOptions.languageRepairEnabled).disabled(model.speechOptions.language != "auto")
                HStack {
                    Button("선택 채널 10초 미리듣기") { model.playChannelPreview() }.disabled(model.selectedSpeechClips.isEmpty)
                    Button("정지") { model.stopAudition() }.disabled(model.auditionID == nil)
                }
                TextField("이름·전문용어 힌트 · 500자 이내", text: $model.speechOptions.glossary).textFieldStyle(.roundedBorder)
            }.disabled(model.busyDocument)
            DisclosureGroup("자막 번역 설정") {
                Picker("번역 언어", selection: $model.translationTargetLanguage) {
                    ForEach(CaptionLanguage.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0.rawValue) }
                }
                Picker("원문 언어", selection: $model.translationSourceLanguage) {
                    Text("자동 · 음성 인식 결과 사용").tag("auto")
                    ForEach(CaptionLanguage.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0.rawValue) }
                }
                Toggle("원문·번역을 함께 표시", isOn: $model.bilingualTranslation)
                Toggle("새 번역 자막을 안전 영역에 맞춤", isOn: $model.fitNewTranslatedCaptions)
                Text("새로 생성한 자막의 크기·위치만 조정합니다. 문구와 시간, 직접 고친 번역은 유지합니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                Picker("번역 말투", selection: $model.translationStyle) {
                    ForEach(TranslationStyle.allCases, id: \.self) { Text(UIL10n.text($0.label)).tag($0.rawValue) }
                }
                GlossaryEditor(model: model)
                TextField("빠른 용어집 · 이번 번역에만 · 원문=번역, 줄마다", text: $model.translationGlossaryText)
                    .textFieldStyle(.roundedBorder)
                Button("번역 생성·오래된 자동 번역 갱신") { model.translateCaptionTracks() }.disabled(model.captionClips.isEmpty)
                let held = model.captionsNeedingLanguageReview
                if !held.isEmpty {
                    Text(UIL10n.format("ui.translate.heldCount", held.count)).font(JH.Font.micro).foregroundStyle(JH.Palette.warning)
                    Menu("언어를 지정하고 번역") {
                        if let suggested = model.suggestedLanguageForHeldCaptions, let language = CaptionLanguage(rawValue: suggested) {
                            Button(UIL10n.format("ui.translate.heldSuggested", UIL10n.text(language.label))) { model.confirmHeldCaptions(as: suggested) }
                            Divider()
                        }
                        ForEach(CaptionLanguage.allCases, id: \.self) { language in
                            Button(UIL10n.text(language.label)) { model.confirmHeldCaptions(as: language.rawValue) }
                        }
                    }.disabled(model.busyDocument)
                }
                Text("최신 번역과 직접 고친 번역은 보존합니다. 수동 번역 교체는 자막 목록의 ‘이 번역 새로 생성’을 사용하세요. 실행취소할 수 있습니다.").font(JH.Font.micro)
                Button("원문 자막 표시") { model.showOriginalCaptionTracks() }.disabled(model.captionClips.isEmpty)
                Text("한국어·일본어·영어 상호 번역 · macOS 26 이상 · Apple 번역 언어팩 필요. 원문은 숨긴 트랙에 보존하며 번역은 별도로 교정할 수 있습니다.").font(JH.Font.micro)
            }.disabled(model.busyDocument)
            if model.translationActive {
                ProgressView(); Text(model.productivityStatus).font(JH.Font.micro)
                Button("번역 취소") { model.cancelProductivity() }
            }
            if model.transcriptionReady {
                Button("자동 자막 생성") { model.transcribeSelection() }
                    .buttonStyle(.jhPrimary).disabled(model.selectedSpeechClips.isEmpty || model.busyDocument)
            } else {
                Text("파일 선택 전에 모델을 설치할 필요는 없습니다. 음성 인식 실행 전 모델을 설치하세요.").font(JH.Font.micro).foregroundStyle(.secondary)
                Button("Whisper 모델 설치…") { model.installSpeechModel() }.disabled(model.busyDocument)
            }
            if model.transcriptionActive {
                ProgressView(value: model.transcriptionProgress).accessibilityLabel("음성 인식 진행률")
                Text(model.productivityStatus).font(JH.Font.micro)
                if let detail = model.transcriptionDetail { Text(SpeechTools.describe(detail)).font(JH.Font.micro).foregroundStyle(.secondary) }
                Button("자막 생성 취소") { model.cancelProductivity() }
            }
            DisclosureGroup("자막 평가") {
                Text("사람 검수 JSON은 원본·구간·언어·검수 버전을 확인합니다. 일반 SRT/TXT는 대본 비교이며 검수된 정답으로 인증하지 않습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                HStack {
                    Button("옆 대본으로 평가") { model.evaluateSelectedCaptions() }
                    Button("일반 대본 선택…") { model.chooseReferenceAndEvaluate() }
                }.disabled(model.selectedSpeechClips.isEmpty || model.busyDocument)
                Button("사람 검수 JSON 평가…") { model.chooseHumanReferenceAndEvaluate() }.disabled(model.selectedSpeechClips.isEmpty || model.busyDocument)
                if let reason=model.evaluationAttemptReason,model.evaluationRetainedPrevious {
                    Text(UIL10n.text("이번 평가: 수치 없음 · ") + reason).font(JH.Font.micro).foregroundStyle(.secondary)
                }
                Text("글자 오류율은 띄어쓰기를 제외합니다. 한국어 단어 오류율은 어절 기준이라 띄어쓰기의 영향을 받습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                if model.evaluationActive {
                    ProgressView(value:model.evaluationProgress).accessibilityLabel("정확도 평가 진행률")
                    Text(model.productivityStatus).font(JH.Font.micro)
                    Button("평가 취소") { model.cancelProductivity() }
                }
                if let report = model.lastEvaluation {
                    if model.evaluationActive || model.evaluationRetainedPrevious { Text("이전 완료 평가").font(JH.Font.micro).foregroundStyle(.secondary) }
                    Text(EditorModel.summary(report)).font(JH.Font.micro)
                    if let human=report.humanReference {
                        Text(UIL10n.text("시간 평가: ") + human.timingReason).font(JH.Font.micro).foregroundStyle(.secondary)
                        Text("검수자 선언에 근거한 평가입니다. 앱이 실제 청취 여부를 인증하지는 않습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
                    }
                    if let url = model.lastEvaluationReportURL { Button("보고서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                }
            }
            Text("영상 가져오기 → 음성 언어 자동 감지 → 원문 자막 → 선택 언어로 번역. 자동 생성을 끄면 기존처럼 타임라인에서 선택 후 생성할 수 있습니다.").font(JH.Font.caption).foregroundStyle(.secondary)
            Text("여러 클립도 함께 선택할 수 있습니다. 수정한 자막은 유지합니다. 교체 옵션을 끄면 새 자막을 추가합니다. 음성은 외부로 업로드하지 않습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
        }.buttonStyle(.jhTool).font(JH.Font.caption)
            .onAppear { model.refreshTranscriptionStatus(); model.refreshCheckpointSummaries() }
            .onChange(of: model.selectedClipIDs) { model.refreshCheckpointSummaries() }
            .onChange(of: model.speechOptions) { model.refreshCheckpointSummaries() }
            .onChange(of: model.skipNonSpeech) { model.refreshCheckpointSummaries() }
            .onChange(of: model.voiceActivityPolicy) { model.refreshCheckpointSummaries() }
            .onChange(of: model.speechModelID) { model.refreshCheckpointSummaries() }
            .onChange(of: model.speechOptions.language) { if model.usesSystemSpeech { model.refreshTranscriptionStatus() } }
    }
    /// "구간 3/12 · 원본 10:00~ · 재사용 2 · 남은 예상 약 4분" — the estimate appears only once
    /// this run has recognised a window, so a resumed run never shows an invented number.
    static func describe(_ detail: TranscriptionProgress) -> String {
        func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
        var parts = ["구간 \(detail.windowIndex + 1)/\(detail.windowCount)", "원본 \(clock(detail.windowSourceStart))부터"]
        if detail.reusedWindows > 0 { parts.append("재사용 \(detail.reusedWindows)") }
        if detail.skippedWindows > 0 { parts.append("무음 건너뜀 \(detail.skippedWindows)") }
        if let remaining = detail.estimatedRemainingSeconds { parts.append(remaining < 60 ? "남은 예상 1분 미만" : "남은 예상 약 \(Int((remaining / 60).rounded()))분") }
        else { parts.append("남은 시간 계산 중") }
        return parts.joined(separator: " · ")
    }
}

struct TrackManager: View {
    @ObservedObject var model: EditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Menu("트랙 추가") {
                Button("오버레이") { model.addTrack(.overlay) }
                Button("오디오") { model.addTrack(.audio) }
                Button("자막") { model.addTrack(.title) }
            }
            ForEach(model.project.sequence.tracks) { track in
                TrackSettingsRow(model: model, track: track)
            }
            Text("트랙 순서는 합성 순서입니다. 클립 속성에서 다른 트랙으로 옮길 수 있습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
        }
    }
}

struct SafeAreaOverlay: View {
    let width: Int
    let height: Int
    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / Double(width), geometry.size.height / Double(height))
            let w = Double(width) * scale, h = Double(height) * scale
            Rectangle().stroke(.yellow.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .frame(width: w * 0.8, height: h * 0.8)
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct TrackSettingsRow: View {
    @ObservedObject var model: EditorModel
    let track: Track
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField("트랙 이름 · Enter로 적용", text: $name).font(JH.Font.label).disabled(track.isLocked)
                .onAppear { name = track.name }.onChange(of: track.name) { _, value in name = value }
                .onSubmit {
                    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { name = track.name; return }
                    var value = track; value.name = name; if !model.perform(.updateTrack(value)) { name = track.name }
                }
            Toggle("리플 편집에 함께 이동", isOn: Binding(get: { track.syncLocked == true }, set: { value in var copy = track; copy.syncLocked = value; model.perform(.updateTrack(copy)) })).font(JH.Font.micro).disabled(track.isLocked)
            HStack {
                Button { model.reorderTrack(track, by: -1) } label: { Image(systemName: "arrow.up") }.help("트랙 위로")
                Button { model.reorderTrack(track, by: 1) } label: { Image(systemName: "arrow.down") }.help("트랙 아래로")
                Spacer()
                Button("빈 트랙 삭제") { model.perform(.removeTrack(track.id)) }.disabled(track.kind == .video || !track.clips.isEmpty || track.isLocked)
            }.font(JH.Font.micro).buttonStyle(.borderless)
        }
    }
}

/// Voice-activity status and the “captions over silence” check.
struct VoiceActivityRow: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    var body: some View {
        let _ = uiLocale.identifier // Refresh dynamic localized review counts.
        VStack(alignment: .leading, spacing: 4) {
            if let report = model.lastVoiceActivity { Text(VoiceActivitySummary.describe(report)).font(JH.Font.micro).foregroundStyle(.secondary) }
            HStack {
                Button("무음·음악 위 자막 확인") { model.checkCaptionsAgainstVoiceActivity() }
                    .disabled(model.selectedSpeechClips.isEmpty || model.busyDocument)
                if !model.silentCaptionWarnings.isEmpty { Text(UIL10n.format("확인 필요 %ld개", model.silentCaptionWarnings.count)).font(JH.Font.micro).foregroundStyle(JH.Palette.warning) }
            }
        }
    }
}

/// One-click auto edit (2026-11-08): captions from the whole clip, then the silences between sentences
/// removed on every track. Each step is the editor's own tool and stays its own Undo step.
struct AutoEditCard: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var model: EditorModel
    var body: some View {
        let _ = uiLocale.identifier // Re-evaluate dynamic String lookups when the in-app language changes.
        VStack(alignment: .leading, spacing: 6) {
            Label("원클릭 자동 편집", systemImage: "wand.and.stars").font(JH.Font.label.weight(.semibold))
            Text("자막을 만들고 말 사이 무음을 지웁니다. 단계마다 실행 취소할 수 있습니다.").font(JH.Font.micro).foregroundStyle(.secondary)
            Toggle("음성 정리 (배경 소음 줄이기)", isOn: $model.autoEditOptions.cleanVoice)
            Toggle("자동 자막", isOn: $model.autoEditOptions.captions)
            Toggle("말하는 단어 강조 (쇼츠 스타일)", isOn: $model.autoEditOptions.highlightWords).disabled(!model.autoEditOptions.captions)
            Toggle("무음 지우기", isOn: $model.autoEditOptions.removeSilence)
            if model.autoEditOptions.removeSilence {
                Text("선택 구간의 모든 트랙을 함께 자르고 뒤쪽을 당깁니다. 다른 대사·음악·자막도 영향을 받습니다. 한 번의 실행취소로 복원할 수 있습니다.")
                    .font(JH.Font.micro).foregroundStyle(.secondary)
            }
            if let step = model.autoEditStep {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(step).font(JH.Font.micro)
                    Spacer(minLength: 0)
                    Button("멈추기") { model.cancelAutoEdit() }
                }
            } else {
                Button("자동 편집 시작") { model.runAutoEdit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busyDocument || model.autoEditProblem != nil)
                if let problem = model.autoEditProblem { Text(problem).font(JH.Font.micro).foregroundStyle(.orange) }
            }
        }
        .font(JH.Font.caption)
        .disabled(model.isExporting)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }
}
