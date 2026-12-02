import Foundation
import AppKit
import CryptoKit
import JHCutCore

/// Uses actual UIL10n/AppUILanguage from App/EditorModel.swift, never a copied implementation.
/// No editor construction, app launch, standard preference writes, or network requests.
@main struct UILocalizationProbe {
    // Actual UIL10n.format call sites. Ordinary percentage prose is not a format input.
    static let captionFormatKeys: Set<String> = [
        "현재 원본·설정으로 재사용 가능 · %ld/%ld구간",
        "보관된 인식 기록 %ld개 · 현재 원본·설정의 재사용 확인 전",
        "채널 %ld",
        "확인 필요 %ld개",
        "원본: %@%@",
        " · 채널 %ld",
        "선택 %ld개 · 숨긴 원문·번역 트랙은 바꾸지 않습니다",
    ]
    static func catalog(_ url: URL) throws -> [String: String] {
        guard let result = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil) as? [String: String] else { throw ProjectError("Catalog is not an OpenStep string dictionary") }
        return result
    }
    static func specifiers(_ text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"%(?:[0-9]+\$)?[-+ #0]*(?:[0-9]+|\*)?(?:\.(?:[0-9]+|\*))?(?:hh|h|ll|l|L|z|j|t)?[@diuoxXfFeEgGaAcCsSp%]"#)
        let value = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: value.length)).map { value.substring(with: $0.range) }.filter { $0 != "%%" }
    }
    static func hashes(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for code in UIL10n.supportedLanguages { result[code] = SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(code + ".lproj/Localizable.strings"))).map { String(format: "%02x", $0) }.joined() }
        return result
    }
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        let output = try ProbeWorkspace.prepare(defaultPath: "Artifacts/UILocalizationProbe")
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JHCUT_UI_LOCALIZATION_RESOURCE_ROOT"] ?? "Resources/Localization", isDirectory: true).standardizedFileURL
        var checks: [[String: Any]] = []
        func check(_ name: String, _ passed: Bool, _ detail: String = "") { checks.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
        let suiteName = "studio.jhcut.probe.localization." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suiteName) else { throw ProjectError("Temporary defaults unavailable") }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)
        let beforeLanguages = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String]
        let beforeStandardSelection = UserDefaults.standard.string(forKey: UIL10n.preferenceKey)
        let beforeHashes = try hashes(source)
        check("English first preference selects English without persisting", UIL10n.language(defaults: defaults, preferred: ["en-US", "ko-KR"]) == "en" && defaults.string(forKey: UIL10n.preferenceKey) == nil)
        check("Korean first preference selects Korean", UIL10n.language(defaults: defaults, preferred: ["ko-KR", "en-US"]) == "ko")
        check("Unsupported preferred language preserves Korean fallback", UIL10n.language(defaults: defaults, preferred: ["ja-JP"]) == "ko")
        check("Chinese system preferences select the offered Simplified Chinese interface",
              ["zh-Hans", "zh-CN", "zh-Hant-TW"].allSatisfy { UIL10n.language(defaults: defaults, preferred: [$0]) == "zh-Hans" })
        check("Empty preferred language list preserves Korean fallback", UIL10n.language(defaults: defaults, preferred: []) == "ko")
        defaults.set("en", forKey: UIL10n.preferenceKey)
        check("Saved English overrides Korean preference", UIL10n.language(defaults: defaults, preferred: ["ko-KR"]) == "en")
        defaults.set("ko", forKey: UIL10n.preferenceKey)
        check("Saved Korean overrides English preference", UIL10n.language(defaults: defaults, preferred: ["en-US"]) == "ko")
        defaults.set("invalid", forKey: UIL10n.preferenceKey)
        check("Invalid saved preference is ignored", UIL10n.language(defaults: defaults, preferred: ["en-GB"]) == "en")
        check("Observable ignores invalid persisted language on initialization", AppUILanguage(defaults: defaults, preferred: ["en-GB"]).selection == "en")
        defaults.removeObject(forKey: UIL10n.preferenceKey)
        let language = AppUILanguage(defaults: defaults, preferred: ["en-US"])
        check("Actual observable initializes English without persisting", language.selection == "en" && language.locale.identifier == "en" && defaults.string(forKey: UIL10n.preferenceKey) == nil)
        language.selection = "ko"
        check("Observable persists Korean to temporary domain", language.locale.identifier == "ko" && defaults.string(forKey: UIL10n.preferenceKey) == "ko")
        language.selection = "en"
        check("Observable persists English to temporary domain", language.locale.identifier == "en" && defaults.string(forKey: UIL10n.preferenceKey) == "en")
        language.selection = "xx"
        check("Observable rejects invalid language without overwriting persistence", language.selection == "en" && defaults.string(forKey: UIL10n.preferenceKey) == "en")
        check("New observable restores saved English", AppUILanguage(defaults: defaults, preferred: ["ko-KR"]).selection == "en")
        language.selection = "zh-Hans"
        check("Chinese preference survives a new app instance and overrides English",
              AppUILanguage(defaults: defaults, preferred: ["en-US"]).locale.identifier == "zh-Hans")
        let zh = try catalog(source.appendingPathComponent("zh-Hans.lproj/Localizable.strings"))
        let ko = try catalog(source.appendingPathComponent("ko.lproj/Localizable.strings")), en = try catalog(source.appendingPathComponent("en.lproj/Localizable.strings"))
        check("Real catalogs parse and contain first-use translations", !ko.isEmpty && en["미디어 가져오기…"] == "Import Media…" && en["저장하지 않은 변경사항이 있습니다."] == "You have unsaved changes.")
        check("Real catalog keys match exactly", Set(ko.keys) == Set(en.keys), "ko=\(ko.count) en=\(en.count)")
        check("All translated catalog values are nonempty", ko.values.allSatisfy { !$0.isEmpty } && en.values.allSatisfy { !$0.isEmpty })
        check("Every declared caption format key exists in both catalogs", captionFormatKeys.isSubset(of: Set(ko.keys)) && captionFormatKeys.isSubset(of: Set(en.keys)))
        let mismatch = try ko.keys.filter { $0.hasPrefix("ui.") || captionFormatKeys.contains($0) }.sorted().filter { try specifiers(ko[$0]!) != specifiers(en[$0] ?? "") }
        check("Every declared format (ui.* and seven caption keys) preserves argument types widths and order", mismatch.isEmpty, mismatch.joined(separator: ", "))
        let formattedKeys = en.keys.filter { $0.hasPrefix("ui.") || $0.contains("%@") || captionFormatKeys.contains($0) }
        let chineseMismatch = try formattedKeys.filter { try specifiers(en[$0]!) != specifiers(zh[$0] ?? "") }
        check("Chinese bundle has all UI keys and preserves every declared format argument",
              Set(zh.keys) == Set(en.keys) && chineseMismatch.isEmpty, chineseMismatch.joined(separator: ", "))
        let fixture = output.appendingPathComponent("Fixture.bundle")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "studio.jhcut.probe.resources." + UUID().uuidString, "CFBundlePackageType": "BNDL", "CFBundleDevelopmentRegion": "ko", "CFBundleLocalizations": UIL10n.supportedLanguages], format: .xml, options: 0).write(to: fixture.appendingPathComponent("Info.plist"))
        for code in UIL10n.supportedLanguages { try FileManager.default.copyItem(at: source.appendingPathComponent(code + ".lproj"), to: fixture.appendingPathComponent(code + ".lproj")) }
        guard let bundle = Bundle(url: fixture) else { throw ProjectError("Resource fixture bundle unavailable") }
        check("Chinese app resources cover import, timeline and export",
              UIL10n.text("미디어 가져오기…", bundle: bundle, language: "zh-Hans") == "导入媒体…" &&
              UIL10n.text("타임라인", bundle: bundle, language: "zh-Hans") == "时间线" &&
              UIL10n.text("영상 출력", bundle: bundle, language: "zh-Hans") == "导出视频")
        let sampleName = "韩语·서울·100% %@.jhcut"
        check("Chinese status preserves multilingual user names verbatim",
              UIL10n.format("ui.saved.file", bundle: bundle, language: "zh-Hans", arguments: [sampleName]) == "已保存 · " + sampleName)
        check("Actual helper reads English from temporary bundle", UIL10n.text("미디어 가져오기…", bundle: bundle, language: "en") == "Import Media…")
        check("Actual helper reads Korean from temporary bundle", UIL10n.text("미디어 가져오기…", bundle: bundle, language: "ko") == "미디어 가져오기…")
        check("English model guidance explicitly permits editing and export", UIL10n.text("자동 자막에는 음성 모델이 필요합니다. 모델 없이도 이 영상을 편집하고 출력할 수 있습니다.", bundle: bundle, language: "en") == "Auto captions need a speech model. You can edit and export this video now.")
        check("Korean model guidance explicitly permits editing and export", UIL10n.text("자동 자막에는 음성 모델이 필요합니다. 모델 없이도 이 영상을 편집하고 출력할 수 있습니다.", bundle: bundle, language: "ko") == "자동 자막에는 음성 모델이 필요합니다. 모델 없이도 이 영상을 편집하고 출력할 수 있습니다.")
        check("English recovery explains original preservation and separate Save As", UIL10n.text("복구본을 새 문서로 열었습니다. 원본은 보존됩니다. 다른 이름으로 저장하세요.", bundle: bundle, language: "en") == "Recovery opened as a new document. The original is preserved. Use Save As to keep this copy.")
        check("Recovery error retains the exact underlying diagnostic", UIL10n.format("ui.recovery.read.failure", bundle: bundle, language: "en", arguments: ["원인 100% %@"]) == "Could not read recovery copies: 원인 100% %@")
        check("Relink progress retains both counts and individual followup", UIL10n.format("ui.relink.result", bundle: bundle, language: "en", arguments: [Int(2),Int(3)]) == "Relinked 2 of 3 originals · Relink any remaining files individually.")
        check("Missing translation key remains verbatim", UIL10n.text("unknown.key.%@.한글", bundle: bundle, language: "en") == "unknown.key.%@.한글")
        check("Unsupported explicit language uses safe fallback", UIL10n.text("저장", bundle: bundle, language: "fr") == "저장")
        let support = output.appendingPathComponent("설정 · 100% %@")
        var setup = StartupDiagnostics.Environment(bundleURL: fixture, infoDictionary: [:],
            supportDirectory: support, whisper: WhisperConfiguration(runtimeURL: URL(fileURLWithPath: "/usr/bin/true"),
                modelURL: output.appendingPathComponent("missing-model.bin")),
            systemVersion: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0),
            freeBytes: 20_000_000_000, translationPairs: ["한국어→일본어", "영어→한국어"])
        let report = StartupDiagnostics.run(setup)
        let rows = report.items.map { UIL10n.installationItem($0, bundle: bundle, language: "en") }
        let modelAdvice = rows.first { $0.id == "model" }?.advice ?? ""
        let megabytes = setup.whisper.modelSpec.byteCount / 1_000_000
        check("Missing-model guidance shows the measured size and permits editing and export",
              modelAdvice.contains("about \(megabytes) MB") && modelAdvice.contains("edit and export without the model"))
        check("Settings folder is literal, installed language pairs and available storage are translated",
              rows.first { $0.id == "support" }?.advice == support.path &&
              rows.first { $0.id == "translation" }?.advice == "Korean → Japanese, English → Korean" &&
              rows.first { $0.id == "disk" }?.advice == "20 GB available")
        check("Switching installation checks to Korean restores every original field",
              report.items.map { UIL10n.installationItem($0, bundle: bundle, language: "ko") } == report.items)
        setup.freeBytes = 123_000_000
        setup.supportDirectory = fixture.appendingPathComponent("Info.plist")
        let warnings = StartupDiagnostics.run(setup).items.map { UIL10n.installationItem($0, bundle: bundle, language: "en") }
        check("Low storage and an unwritable support folder give actionable English guidance",
              warnings.first { $0.id == "disk" }?.title == "Low storage space (123 MB)" &&
              warnings.first { $0.id == "support" }?.advice.hasPrefix("Check permissions for the folder " + setup.supportDirectory.path) == true)
        // 2026-11-08: engine error and status messages in the English UI.
        check("An engine error is shown in English", UIL10n.message("SRT에 자막이 없습니다.", bundle: bundle, language: "en") == "The SRT file has no captions.")
        check("A message template copies its value across", UIL10n.message("원본을 열 수 없습니다: 인터뷰 100% A.mov", bundle: bundle, language: "en") == "Cannot open the source: 인터뷰 100% A.mov")
        check("A template with two values keeps their order", UIL10n.message("프레임 수가 예상과 다릅니다: 449 / 450", bundle: bundle, language: "en") == "The frame count differs from the expected: 449 / 450")
        check("A template with a value inside the sentence matches", UIL10n.message("SRT 12번 구간의 시간 형식이 올바르지 않습니다.", bundle: bundle, language: "en") == "SRT block 12 has an invalid time format.")
        check("A composed message translates part by part and keeps unknown parts as written",
              UIL10n.message("SRT에 자막이 없습니다. · 알 수 없는 부분", bundle: bundle, language: "en") == "The SRT file has no captions. · 알 수 없는 부분")
        check("A translated prefix keeps the rest (names) as written",
              UIL10n.message("선택 범위의 자막 트랙 잠금을 해제하세요: 자막 1", bundle: bundle, language: "en") == "Unlock the caption tracks in the selected range: 자막 1")
        check("The Korean UI shows messages unchanged", UIL10n.message("원본을 열 수 없습니다: A.mov", bundle: bundle, language: "ko") == "원본을 열 수 없습니다: A.mov")
        check("Every catalog template has matching %@ counts", UIL10n.templates(bundle: bundle, language: "en").allSatisfy { $0.output.components(separatedBy: "%@").count - 1 == $0.pattern.numberOfCaptureGroups } && !UIL10n.templates(bundle: bundle, language: "en").isEmpty)
        // These strings are the persisted values produced by the export workflow, independent of UI language.
        let oldSummary = "출력 검사 경고 · 경고 3개 · 자막 번인 확인 0/3"
        let englishSummary = "Export check has warnings · Warnings: 3 · Burned-in captions verified 0/3"
        let quoted = "재생 · 저장 · 100% %@\n다시 시도"
        let observed = OutputQualityIssue(severity: .warning, code: "burnIn",
            message: "출력 화면에서 자막이 확인되지 않음(일치 51%) · " + quoted, time: 0)
        let observedBefore = observed
        check("Existing Korean export summary renders in English and switches back", UIL10n.exportStatus(oldSummary, bundle: bundle, language: "en") == englishSummary
              && UIL10n.exportStatus(oldSummary, bundle: bundle, language: "ko") == oldSummary)
        check("Export warning translates only its generated heading and measured share",
              UIL10n.exportIssue(observed, bundle: bundle, language: "en") == "Caption not detected in the exported frame (51% match) · " + quoted
              && UIL10n.exportIssue(observed, bundle: bundle, language: "ko") == observed.message && observed == observedBefore)
        let arbitrary = OutputQualityIssue(severity: .info, code: "unknown-future-field", message: quoted)
        check("Unknown diagnostic details remain literal", UIL10n.exportIssue(arbitrary, bundle: bundle, language: "en") == quoted)
        let error = OutputQualityIssue(severity: .error, code: "subtitleUnreadable", message: "SRT를 해석하지 못했습니다: " + quoted)
        check("SRT error retains original underlying detail", UIL10n.exportIssue(error, bundle: bundle, language: "en") == "Could not read SRT: " + quoted)
        let file = "저장 · 재생 · 100% %@.mp4"
        let preserved = "영상 보존됨 · " + file + " · " + oldSummary
        check("A saved video result translates the summary while preserving every filename character",
              UIL10n.editorMessage(preserved, exportedFile: file, qualityStatus: oldSummary, bundle: bundle, language: "en") == "Video saved · " + file + " · " + englishSummary)
        check("Saved projects and cancelled exports retain literal filenames under both languages",
              UIL10n.editorMessage("저장됨 · " + file, bundle: bundle, language: "en") == "Saved · " + file
              && UIL10n.editorMessage("출력 취소 · " + file, bundle: bundle, language: "en") == "Export cancelled · " + file
              && UIL10n.editorMessage("출력 취소 · " + file, bundle: bundle, language: "ko") == "출력 취소 · " + file)
        check("Export retry, progress and cancelled detail render in English", UIL10n.exportStatus("출력이 멈춰 처음부터 다시 출력합니다 · 2/3번째 시도", bundle: bundle, language: "en") == "Export stalled. Restarting from the beginning · Attempt 2/3"
              && UIL10n.exportStatus("영상 출력 취소", bundle: bundle, language: "en") == "Video export cancelled"
              && UIL10n.exportStatus("출력 파일 검사 37%", bundle: bundle, language: "en") == "Checking exported file: 37%")
        check("All three codec label choices follow the picker and save-panel language",
              ExportJob.Codec.allCases.map { UIL10n.text($0.label, bundle: bundle, language: "en") } == ["H.264 · Compatibility", "HEVC · High efficiency", "ProRes 422 · Editing"]
              && ExportJob.Codec.allCases.allSatisfy { UIL10n.text($0.label, bundle: bundle, language: "ko") == $0.label })
        let commandLabels = ["말로 편집하기", "편집 요청", "해석", "이렇게 편집합니다", "적용", "취소", "예시"]
        check("Command popover headings, input label and buttons use the selected language",
              commandLabels.map { UIL10n.text($0, bundle: bundle, language: "en") } == ["Edit by Request", "Edit request", "Interpret", "Planned edits", "Apply", "Cancel", "Examples"]
              && commandLabels.allSatisfy { UIL10n.text($0, bundle: bundle, language: "ko") == $0 })
        let trimRefusal = "앞에서 자를 길이가 전체 길이보다 짧아야 합니다."
        check("Out-of-range command refusal switches with the app language",
              UIL10n.text(trimRefusal, bundle: bundle, language: "en") == "The length to cut from the start must be shorter than the whole length."
              && UIL10n.text(trimRefusal, bundle: bundle, language: "ko") == trimRefusal)
        check("Command plan and parser rejection keep authored text intact",
              UIL10n.format("ui.nl.title", bundle: bundle, language: "en", arguments: ["0:05.00", 3.0, quoted]).contains(quoted)
              && UIL10n.format("ui.nl.fail.unknown", bundle: bundle, language: "en", arguments: [quoted]).contains(quoted))
        let empty = output.appendingPathComponent("Empty.bundle")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "studio.jhcut.probe.empty." + UUID().uuidString, "CFBundlePackageType": "BNDL"], format: .xml, options: 0).write(to: empty.appendingPathComponent("Info.plist"))
        guard let emptyBundle = Bundle(url: empty) else { throw ProjectError("Empty resource fixture bundle unavailable") }
        check("Missing language resource retains readable literal", UIL10n.text("저장", bundle: emptyBundle, language: "en") == "저장")
        check("Missing language resource retains readable named format", UIL10n.format("ui.saved.file", bundle: emptyBundle, language: "en", arguments: ["내 원본 100%.jhcut"]) == "저장됨 · 내 원본 100%.jhcut")
        check("Reusable caption-region format retains both singular and multiple counts", [(1, 3), (2, 4)].allSatisfy { done, total in
            UIL10n.format("현재 원본·설정으로 재사용 가능 · %ld/%ld구간", bundle: bundle, language: "en", arguments: [done, total]) == "Reusable regions with the current source and settings: \(done)/\(total)"
        })
        check("Stored caption-record format retains count and unverified-reuse warning", [1, 2].allSatisfy { count in
            UIL10n.format("보관된 인식 기록 %ld개 · 현재 원본·설정의 재사용 확인 전", bundle: bundle, language: "en", arguments: [count]) == "Saved transcription records: \(count) · Reuse with the current source and settings has not been checked"
        })
        check("Caption channel picker format renders one and thirty-two", [1, 32].allSatisfy { channel in
            UIL10n.format("채널 %ld", bundle: bundle, language: "en", arguments: [channel]) == "Channel \(channel)"
        })
        check("Caption review-count format handles singular and multiple without noun agreement", [1, 3].allSatisfy { count in
            UIL10n.format("확인 필요 %ld개", bundle: bundle, language: "en", arguments: [count]) == "\(count) to review"
        })
        let captionFilename = "저장 100% %@ 한국어_日本語.mov"
        let captionSourceEnglish = UIL10n.format("원본: %@%@", bundle: bundle, language: "en", arguments: [captionFilename, " · Channel 1"])
        let captionSourceKorean = UIL10n.format("원본: %@%@", bundle: bundle, language: "ko", arguments: [captionFilename, " · 채널 1"])
        check("Caption speaker-source format preserves adversarial filename and suffix literally in both languages", captionSourceEnglish == "Source: " + captionFilename + " · Channel 1" && captionSourceKorean == "원본: " + captionFilename + " · 채널 1")
        check("Caption speaker-channel suffix format retains separator and channel counts", [1, 2].allSatisfy { channel in
            UIL10n.format(" · 채널 %ld", bundle: bundle, language: "en", arguments: [channel]) == " · Channel \(channel)"
        })
        check("Caption batch-count format handles one and multiple with hidden-track scope", [1, 3].allSatisfy { count in
            UIL10n.format("선택 %ld개 · 숨긴 원문·번역 트랙은 바꾸지 않습니다", bundle: bundle, language: "en", arguments: [count]) == "\(count) selected · Hidden original and translation tracks are unchanged"
        })
        let filename = "내 원본 100% %@ 日本語.mov"
        check("English library preview preserves asset names literally", UIL10n.format("ui.library.asset.preview", bundle: bundle, language: "en", arguments: [filename]) == "Preview " + filename)
        check("Library duration uses English units and decimal precision", UIL10n.format("ui.library.seconds", bundle: bundle, language: "en", arguments: [12.25]) == "12.2 s · ")
        let backupLabel = UIL10n.format("ui.project.backup.picker", bundle: bundle, language: "en", arguments: [filename, "2026-10-15 23:01:02.345", "1234abcd", "Unsaved Changes Not Included"])
        check("Backup picker retains filename timestamp identifier and saved-document scope", backupLabel.contains(filename) && backupLabel.contains("2026-10-15 23:01:02.345") && backupLabel.contains("1234abcd") && backupLabel.contains("Unsaved Changes Not Included") && backupLabel.contains("Last Saved Document") && backupLabel.contains("Original Media Not Included"), backupLabel)
        check("Headless project format retains readable Korean fallback", UIL10n.format("ui.project.asset.relink", bundle: emptyBundle, language: "en", arguments: [filename]) == filename + " 재연결")
        check("English substitution preserves filename bytes and percent signs", UIL10n.format("ui.saved.file", bundle: bundle, language: "en", arguments: [filename]) == "Saved · " + filename)
        check("Korean substitution preserves filename bytes and percent signs", UIL10n.format("ui.saved.file", bundle: bundle, language: "ko", arguments: [filename]) == "저장됨 · " + filename)
        check("Integer progress produces a literal percent sign", UIL10n.format("ui.export.progress", bundle: bundle, language: "en", arguments: [Int(73)]) == "Exporting Video 73%")
        check("Relink substitution preserves names duration order and precision", UIL10n.format("ui.relink.confirm", bundle: bundle, language: "en", arguments: ["원본.mov", "새 파일.mov", 1.25, 2.5]) == "원본.mov → 새 파일.mov\nDuration 1.25 s → 2.50 s\nReplace with the new file?")
        let consent = UIL10n.format("ui.speech.install.consent", bundle: bundle, language: "en", arguments: ["base 다국어", "MIT", Int64(5_123_456_789), Int64(6_123_456_789), "https://example.invalid/model", "https://example.invalid/license", "0123456789abcdef"])
        check("Consent formats values beyond 32 bits without truncation", consent.contains("Download: 5,123,456,789 bytes · Required space: 6,123,456,789 MB"), consent)
        check("Consent retains source license checksum and local disclosure", consent.contains("License: MIT") && consent.contains("https://example.invalid/model") && consent.contains("https://example.invalid/license") && consent.contains("SHA-256: 0123456789abcdef") && consent.contains("speech is processed only on this Mac"))
        var project = Project(name: "새 프로젝트")
        project.sequence.tracks[0].name = "저장"
        project.sequence.tracks[0].clips = [Clip(name: filename, title: Title(text: "일시정지\n자막 원문 100% %@"))]
        let original = project
        for code in ["zh-Hans", "en", "ko", "zh-Hans", "en"] { language.selection = code; _ = UIL10n.format("ui.track.lock", bundle: bundle, language: code, arguments: [project.sequence.tracks[0].name]); _ = UIL10n.format("ui.saved.file", bundle: bundle, language: code, arguments: [project.name]) }
        check("Language changes preserve actual Project names captions and clip names", project == original)
        check("User values equal to translation keys remain literal", UIL10n.format("ui.saved.file", bundle: bundle, language: "en", arguments: [project.name]) == "Saved · 새 프로젝트" && UIL10n.format("ui.track.lock", bundle: bundle, language: "en", arguments: [project.sequence.tracks[0].name]) == "Lock 저장")
        check("Original catalog bytes remain unchanged", try hashes(source) == beforeHashes)
        check("Standard app selection remains unchanged", UserDefaults.standard.string(forKey: UIL10n.preferenceKey) == beforeStandardSelection)
        check("AppleLanguages remains unchanged", UserDefaults.standard.array(forKey: "AppleLanguages") as? [String] == beforeLanguages)
        let failures = checks.filter { ($0["passed"] as? Bool) != true }.count
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "checks": checks, "failures": failures, "catalogEntries": ko.count, "resourceHashes": beforeHashes, "scope": "Real localization helper, observable defaults and catalogs; native UI remains unverified."], options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("result.json"))
        print("UI_LOCALIZATION_RESULT checks=\(checks.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
