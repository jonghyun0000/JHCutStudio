import SwiftUI
import JHCutCore

struct AppLanguagePicker: View {
    @ObservedObject var language: AppUILanguage
    var body: some View {
        Picker(UIL10n.text("앱 언어 / App Language"), selection: $language.selection) {
            Text(verbatim: "한국어").tag("ko")
            Text(verbatim: "English").tag("en")
            Text(verbatim: "简体中文").tag("zh-Hans")
        }
    }
}

/// First-launch guide (2026-11-08): the three steps from footage to a finished video, shown once and
/// again from the Help menu. Not shown when the app is opened with a project (`--project` or a file).
struct WelcomeView: View {
    @ObservedObject var language: AppUILanguage
    @Environment(\.locale) private var uiLocale
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let _ = uiLocale.identifier // Re-evaluate dynamic String lookups when the in-app language changes.
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(UIL10n.text("JH CUT Studio에 오신 것을 환영합니다")).font(.title2.weight(.semibold))
                Text(UIL10n.text("촬영한 영상을 이 Mac 안에서 바로 편집합니다. 영상과 음성은 인터넷으로 보내지 않습니다.")).foregroundStyle(.secondary)
            }
            AppLanguagePicker(language: language).fixedSize()
            step(1, "square.and.arrow.down", "영상 가져오기", "영상을 창에 끌어 놓거나 ⌘I로 가져옵니다. 원본 파일은 바뀌지 않습니다.")
            step(2, "wand.and.stars", "원클릭 자동 편집", "타임라인의 클립을 선택하고 오른쪽 패널의 ‘자동 편집 시작’을 누릅니다. 자막을 만들고 말 사이 무음을 지웁니다. 말하는 단어가 강조되는 쇼츠 자막도 고를 수 있습니다.")
            step(3, "square.and.arrow.up", "출력하기", "⌘E로 MP4를 만듭니다. 세로 쇼츠 버전, 번역 자막, 얼굴 가리기도 같은 패널에 있습니다.")
            Text(UIL10n.text("모든 편집은 ⌘Z로 되돌릴 수 있습니다. 이 안내는 도움말 메뉴에서 다시 볼 수 있습니다.")).font(.callout).foregroundStyle(.secondary)
            HStack { Spacer(); Button(UIL10n.text("시작하기")) { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
        }
        .padding(28)
        .frame(width: 520)
    }
    private func step(_ number: Int, _ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).frame(width: 34, height: 34).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(number). ").font(.headline) + Text(UIL10n.text(title)).font(.headline)
                Text(UIL10n.text(detail)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
