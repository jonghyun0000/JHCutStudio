import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U4 natural-language editing: rule parser (Korean/English), time and amount readers, clause splitting, the planner on
/// a real document model, refusals, the editor flow (preview → one Undo), and — when this Mac has Apple's on-device
/// model — a measured interpretation test whose numbers can only come from the request text.
@main struct NaturalLanguageEditingProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/NaturalLanguageEditingProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // ---- Rule parser ----
        let table: [(String, [NLIntent])] = [
            ("앞 3초 잘라줘", [.trimStart(seconds: 3)]), ("처음 3초 삭제", [.trimStart(seconds: 3)]), ("마지막 2초 지워", [.trimEnd(seconds: 2)]),
            ("1분 10초부터 1분 20초까지 지워", [.cutRange(start: 70, end: 80)]), ("1분부터 끝까지 삭제", [.cutRange(start: 60, end: nil)]), ("30초까지 잘라", [.cutRange(start: 0, end: 30)]),
            ("12초에서 잘라줘", [.split(at: 12)]), ("12초에서 나눠줘", [.split(at: 12)]), ("1분 10초쯤에서 끊어줘", [.split(at: 70)]),
            ("3초에 마커 추가", [.marker(at: 3, name: nil)]), ("마커 추가해줘", [.marker(at: nil, name: nil)]),
            ("배경음악 볼륨을 30%로 줄여줘", [.volume(target: .music, factor: 0.3, absolute: true)]), ("음악 소리 줄여", [.volume(target: .music, factor: 0.7, absolute: false)]),
            ("음악 볼륨 30% 줄여", [.volume(target: .music, factor: 0.7, absolute: false)]), ("볼륨을 절반으로", [.volume(target: .selected, factor: 0.5, absolute: false)]),
            ("대사 볼륨 2배로", [.volume(target: .dialogue, factor: 2, absolute: false)]), ("음악 꺼줘", [.mute(target: .music)]), ("배경음악 음소거", [.mute(target: .music)]),
            ("2배속으로 해줘", [.speed(factor: 2)]), ("속도 0.5배", [.speed(factor: 0.5)]), ("이 장면을 좀 빠르게 돌려줘 2배로", [.speed(factor: 2)]),
            ("3초에 '안녕하세요' 자막 넣어줘", [.title(text: "안녕하세요", at: 3, duration: 3)]), ("\"구독 부탁\" 텍스트를 5초부터 2초 동안 넣어", [.title(text: "구독 부탁", at: 5, duration: 2)]),
            ("군말 지워줘", [.removeFillers]), ("무음 제거해줘", [.removeSilence]), ("장면 나눠줘", [.findScenes]), ("쇼츠 만들어줘", [.findShorts]),
            ("1분 30초로 이동", [.seek(to: 90)]), ("처음으로 가", [.seek(to: 0)]), ("끝으로 이동", [.seekToEnd]), ("되돌려줘", [.undo]), ("다시 실행", [.redo]),
            ("끝에 2초 페이드아웃", [.fadeOut(seconds: 2)]), ("처음에 1초 페이드 인", [.fadeIn(seconds: 1)]), ("1:20부터 1:35까지 잘라", [.cutRange(start: 80, end: 95)]),
            ("앞 삼십 초 잘라줘", [.trimStart(seconds: 30)]), ("앞 10초만 남겨", [.keepStart(seconds: 10)]), ("마지막 15초만 남겨줘", [.keepEnd(seconds: 15)]),
            ("10초부터 40초까지만 남겨", [.keepRange(start: 10, end: 40)]), ("1분 반으로 이동", [.seek(to: 90)]),
            ("앞 3초 자르고 음악 볼륨 50%로 해줘", [.trimStart(seconds: 3), .volume(target: .music, factor: 0.5, absolute: true)]),
            ("앞 3초 잘라줘 그리고 끝에 2초 페이드아웃", [.trimStart(seconds: 3), .fadeOut(seconds: 2)]),
            ("trim the first 3 seconds", [.trimStart(seconds: 3)]), ("cut from 1:10 to 1:20", [.cutRange(start: 70, end: 80)]), ("keep only 0:30 to 1:00", [.keepRange(start: 30, end: 60)]),
            ("split at 12s", [.split(at: 12)]), ("add a marker at 1:05", [.marker(at: 65, name: nil)]), ("set music volume to 30%", [.volume(target: .music, factor: 0.3, absolute: true)]),
            ("lower the music by 30%", [.volume(target: .music, factor: 0.7, absolute: false)]), ("mute the music", [.mute(target: .music)]), ("speed up 2x", [.speed(factor: 2)]),
            ("add title 'Hello' at 3s for 2 seconds", [.title(text: "Hello", at: 3, duration: 2)]), ("remove filler words", [.removeFillers]), ("remove silence", [.removeSilence]),
            ("detect scenes", [.findScenes]), ("find highlights for shorts", [.findShorts]), ("go to 1:30", [.seek(to: 90)]), ("fade out the last 2 seconds", [.fadeOut(seconds: 2)]),
            ("undo", [.undo]), ("trim the first 3 seconds then fade out 2 seconds", [.trimStart(seconds: 3), .fadeOut(seconds: 2)]),
        ]
        var misses: [String] = []
        for (request, expected) in table where (try? NLCommandParser.parse(request).get()) != expected { misses.append(request) }
        check("Rule parser reads \(table.count) Korean and English requests exactly", misses.isEmpty, misses.joined(separator: " | "))
        let refused = ["고양이 사진 넣어줘", "자막 크게 해줘", "이분이 말한 부분 잘라", "잘라줘", "음악 볼륨"].filter { (try? NLCommandParser.parse($0).get()) != nil }
        check("Unsupported, number-less or ambiguous requests are refused instead of guessed", refused.isEmpty, refused.joined(separator: " | "))
        let times: [(String, Double)] = [("1분 반", 90), ("01:02:03.5", 3723.5), ("2m10s", 130), ("삼십오 초", 35), ("열 초", 10), ("한 시간", 3600), ("1.5초", 1.5), ("1:05", 65), ("90초", 90), ("3 seconds", 3)]
        check("Time reader handles clocks, units, halves and spelled-out Korean numbers", times.allSatisfy { NLTimeParser.seconds(in: $0.0) == [$0.1] }, times.filter { NLTimeParser.seconds(in: $0.0) != [$0.1] }.map(\.0).joined(separator: ","))
        check("‘이분’ and ‘두 분’ (people) are not read as minutes", NLTimeParser.seconds(in: "이분이 말한").isEmpty && NLTimeParser.seconds(in: "두 분이 오셨다").isEmpty)
        let amounts: [(String, Double)] = [("30%", 0.3), ("30 퍼센트", 0.3), ("2배", 2), ("0.5x", 0.5), ("절반", 0.5), ("두 배", 2)]
        check("Amount reader handles percent, multiples and words", amounts.allSatisfy { abs((NLAmountParser.factor(in: $0.0)?.value ?? -1) - $0.1) < 1e-9 } && abs((NLAmountParser.factor(in: "-6dB")?.value ?? 0) - 0.501) < 0.001)
        check("Clause splitting keeps commas inside quotes", NLCommandParser.clauses("앞 3초 자르고 \"하나, 둘\" 자막 넣고 끝에 페이드아웃").count == 3)
        check("Quoted titles keep the user's spelling and are not read as times", (try? NLCommandParser.parse("'1분 요약' 제목 넣어줘").get()) == [.title(text: "1분 요약", at: nil, duration: 3)])

        // ---- Planner on a document ----
        let movie = root.appendingPathComponent("talk.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: 60)
        let asset = try await MediaImporter.inspect(url: movie)
        let bed = root.appendingPathComponent("bed.wav"); try AIEditingFixtures.writeTone(bed, seconds: 70, silence: [(0, 70)])
        let music = try await MediaImporter.inspect(url: bed)
        var base = Project(name: "말로 편집"); base.sequence.width = 640; base.sequence.height = 360; base.assets = [asset, music]
        let main = Clip(name: "본편", assetID: asset.id, duration: t(60))
        base.sequence.tracks[0].clips = [main]
        base.sequence.tracks[3].clips = [Clip(name: "배경음악", assetID: music.id, duration: t(60))]
        base.sequence.tracks[2].clips = CaptionEditing.automaticClips(cues: [(5, 8, "안녕하세요"), (8.3, 8.8, "음…"), (9, 12, "오늘의 주제는"), (30, 31, "어어"), (31.5, 35, "감사합니다")]
            .map { CaptionCue(start: t($0.0), duration: t($0.1 - $0.0), text: $0.2) }, source: main, style: Title(text: "", fontSize: 30))
        try ProjectValidator.validate(base)
        func plan(_ request: String, selected: Set<UUID> = [], playhead: Double = 0) throws -> NLEditPlan {
            try NLEditPlanner.plan(try NLCommandParser.parse(request).get(), project: base, context: NLContext(selectedClipIDs: selected, playhead: t(playhead)))
        }
        let trim = try plan("앞 3초 잘라줘")
        check("Trim start removes 3 s from every track", trim.sequence?.duration == t(57) && trim.sequence?.tracks[3].clips.first?.duration == t(57) && trim.summaries == [.remove(start: 0, end: 3)])
        check("Trim end removes the last 2 s", try plan("마지막 2초 지워").sequence?.duration == t(58))
        let range = try plan("10초부터 20초까지 지워")
        check("A range is removed and later captions move earlier", range.sequence?.duration == t(50) && CaptionQuery.entries(in: range.sequence!, role: .original).last?.clip.start == t(21.5))
        check("Keep range leaves only that part", try plan("5초부터 12초까지만 남겨").sequence?.duration == t(7))
        check("Keep the last 15 s", try plan("마지막 15초만 남겨줘").sequence?.duration == t(15))
        let split = try plan("20초에서 나눠줘")
        check("Split at a time cuts the main clip there", split.sequence?.tracks[0].clips.map(\.start) == [.zero, t(20)])
        check("Split at the playhead when no time is given", try plan("나눠줘", playhead: 25).sequence?.tracks[0].clips.map(\.start) == [.zero, t(25)])
        check("A marker is added at the time", try plan("3초에 마커 추가").sequence?.markers?.map(\.time) == [t(3)])
        let volume = try plan("배경음악 볼륨을 30%로 줄여줘")
        check("Music volume is set to 30 % and the dialogue is untouched", volume.sequence?.tracks[3].clips.first?.volume == 0.3 && volume.sequence?.tracks[0].clips.first?.volume == 1)
        check("Dialogue volume doubles", try plan("대사 볼륨 2배로").sequence?.tracks[0].clips.first?.volume == 2)
        check("Muting the music sets its clips silent", try plan("음악 꺼줘").sequence?.tracks[3].clips.first?.volume == 0)
        check("Speed applies to the only main clip", try plan("2배속으로 해줘").sequence?.tracks[0].clips.first?.playbackRate?.multiplier == 2)
        let titled = try plan("3초에 '구독 부탁드려요' 자막 넣어줘")
        let added = titled.sequence?.tracks.flatMap(\.clips).first { $0.title?.text == "구독 부탁드려요" }
        check("A title is added at 3 s for 3 s with the exact text and title role", added?.start == t(3) && added?.duration == t(3) && added.map { CaptionQuery.role(of: $0) } == .title)
        check("A title over existing captions goes on a free title track", titled.sequence.map { s in s.tracks.filter { $0.kind == .title }.allSatisfy { track in
            zip(track.clips.sorted { $0.start < $1.start }, track.clips.sorted { $0.start < $1.start }.dropFirst()).allSatisfy { $0.end <= $1.start } } } == true)
        let fade = try plan("끝에 2초 페이드아웃")
        check("Fade out sets picture and sound fades on the last clip", fade.sequence?.tracks[0].clips.first?.fadeOut == t(2) && fade.sequence?.tracks[0].clips.first?.audioFadeOut == t(2))
        let fillers = try plan("군말 지워줘")
        var fillerSummary = false
        if fillers.summaries.count == 1, case .fillers(let count, let seconds) = fillers.summaries[0] { fillerSummary = count == 2 && abs(seconds - 2.2) < 1e-6 }
        check("Removing fillers deletes the two hesitation captions and their time", fillerSummary && fillers.sequence?.duration == t(57.8) && CaptionQuery.entries(in: fillers.sequence!, role: .original).count == 3, "\(fillers.summaries)")
        let multi = try plan("앞 3초 자르고 음악 볼륨 50%로 해줘")
        check("Two steps apply in order on one result", multi.sequence?.duration == t(57) && multi.sequence?.tracks[3].clips.first?.volume == 0.5 && multi.summaries.count == 2)
        let seekPlan = try plan("1분 30초로 이동"), scenePlan = try plan("장면 나눠줘")
        check("Seek and analysis requests are actions, not document edits", seekPlan.sequence == nil && seekPlan.actions == [.seek(t(60))] && scenePlan.actions == [.findScenes] && scenePlan.sequence == nil)
        var errors = 0
        for bad in ["앞 70초 잘라줘", "80초에서 나눠줘", "되돌려줘 그리고 앞 3초 잘라줘"] { do { _ = try plan(bad) } catch { errors += 1 } }
        var twoClips = base; twoClips.sequence.tracks[0].clips = [Clip(name: "A", assetID: asset.id, duration: t(30)), Clip(name: "B", assetID: asset.id, start: t(30), sourceStart: t(30), duration: t(30))]
        twoClips.sequence.tracks[2].clips = []
        do { _ = try NLEditPlanner.plan([.speed(factor: 2)], project: twoClips, context: NLContext()) } catch { errors += 1 }
        do { _ = try NLEditPlanner.plan([.volume(target: .selected, factor: 0.5, absolute: false)], project: base, context: NLContext()) } catch { errors += 1 }
        check("Impossible requests are refused: too long, outside, undo mixed in, speed without one clip, volume with nothing selected", errors == 5, "\(errors)/5")
        check("A plan is bound to the document it was made for", !trim.matches(fillers.sequence.map { var p = base; p.sequence = $0; return p }!) && trim.matches(base))

        // ---- Editor flow ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: base)
        let reading = await model.interpretCommand("앞 3초 자르고 음악 볼륨 50%로 해줘", allowModel: false)
        check("Interpreting changes nothing and lists both steps", model.project == base && reading.plan?.summaries.count == 2 && reading.modelClauses.isEmpty)
        check("Preview lines describe the edits", reading.plan.map { $0.summaries.map(model.describe) }?.allSatisfy { !$0.isEmpty } == true)
        check("Applying is one Undo step", model.applyCommand(reading) && model.project.sequence.duration == t(57) && model.history.memoryUsage.undoCount == 1, model.message)
        model.undo(); check("Undo restores everything", model.project == base)
        let stale = await model.interpretCommand("마지막 2초 지워", allowModel: false)
        model.history = EditorHistory(project: { var p = base; p.name = "바뀜"; return p }())
        check("A plan made before the document changed is refused", !model.applyCommand(stale) && model.error != nil); model.error = nil
        model.history = EditorHistory(project: base)
        model.selectedClipID = main.id
        model.selectedClipIDs = [main.id, base.sequence.tracks[3].clips[0].id]
        let changedPrimary = await model.interpretCommand("무음 찾아줘", allowModel: false)
        model.selectedClipID = base.sequence.tracks[3].clips[0].id
        check("A preview cannot analyze a different primary clip with the same multiselection",
              changedPrimary.plan != nil && !model.applyCommand(changedPrimary) && !model.productivityBusy && model.project == base)
        model.error = nil
        model.selectedClipIDs = []
        model.selectedClipID = nil
        let seek = await model.interpretCommand("40초로 이동", allowModel: false)
        check("Seek requests move the playhead without changing the document", model.applyCommand(seek) && abs(model.playhead - 40) < 0.05 && model.project == base)
        let unknown = await model.interpretCommand("자막 크게 해줘", allowModel: false)
        check("Unknown requests explain themselves without a plan", unknown.plan == nil && unknown.failure?.isEmpty == false, unknown.failure ?? "")
        let document = root.appendingPathComponent("Commanded.jhcut")
        let titleRequest = await model.interpretCommand("3초에 '구독' 자막 넣어줘", allowModel: false)
        _ = model.applyCommand(titleRequest)
        try ProjectStore.save(model.project, to: document)
        check("Save and reopen keep a title added by request", try ProjectStore.load(from: document).sequence == model.project.sequence)

        // ---- On-device model (measured; only when this Mac has it) ----
        metrics["onDeviceModelAvailable"] = OnDeviceCommandModel.isAvailable
        if OnDeviceCommandModel.isAvailable {
            let labelled: [(String, NLIntent?)] = [
                ("처음 3초는 필요 없어", .trimStart(seconds: 3)), ("마지막 5초는 빼자", .trimEnd(seconds: 5)), ("음악이 너무 시끄러워", .volume(target: .music, factor: 0.7, absolute: false)),
                ("인트로 2초는 없어도 될 것 같아", .trimStart(seconds: 2)), ("배경 음악을 좀 더 잔잔하게", .volume(target: .music, factor: 0.7, absolute: false)),
                ("영상 끝에 서서히 어두워지게", .fadeOut(seconds: 1)), ("make the background music a bit softer", .volume(target: .music, factor: 0.7, absolute: false)),
                ("get rid of the first 4 seconds", .trimStart(seconds: 4)), ("고양이 사진 넣어줘", nil), ("자막 크게 해줘", nil),
            ]
            var correct = 0, wrongEdits: [String] = [], latencies: [Double] = []
            for (request, expected) in labelled {
                let began = Date()
                let reading = await model.interpretCommand(request)
                latencies.append(Date().timeIntervalSince(began))
                let got = reading.plan == nil ? nil : reading.intents.first
                if got == expected { correct += 1 } else if got != nil { wrongEdits.append(request + " → " + String(describing: got!)) }
            }
            metrics["model.correct"] = correct; metrics["model.total"] = labelled.count; metrics["model.wrong"] = wrongEdits; metrics["model.latency"] = latencies
            check("On-device model: free-form requests are understood (measured)", correct >= 8, "\(correct)/\(labelled.count) correct; wrong: \(wrongEdits)")
            let cat = await model.interpretCommand("고양이 사진 넣어줘"), bigger = await model.interpretCommand("자막 크게 해줘")
            check("On-device model: requests outside the supported set produce no edit", cat.plan == nil && bigger.plan == nil)
            let invented = OnDeviceCommandModel.intent(operation: "trimStart", target: "none", direction: "none", clause: "처음 부분은 필요 없어")
            check("A model answer without a time in the request is rejected (numbers never come from the model)", invented == nil)
        } else {
            print("INFO On-device model not available on this Mac; rule parser only (model checks not run).")
        }
        model.history = EditorHistory(project: base)

        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("NATURAL_LANGUAGE_EDITING_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
