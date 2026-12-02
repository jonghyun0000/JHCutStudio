import Foundation
@testable import JHCutCore

@main struct SilenceRemovalProbe {
    static var rows: [[String: Any]] = []
    static func t(_ seconds: Double) -> MediaTime { MediaTime(seconds: seconds) }
    static func check(_ name: String, _ ok: Bool) { rows.append(["name": name, "passed": ok]); print("\(ok ? "PASS" : "FAIL") \(name)") }
    static func rejected(_ work: () throws -> Void) -> Bool { do { try work(); return false } catch { return true } }
    static func result(_ clip: Clip, _ intervals: [(Double, Double)]) -> AudioAnalysisResult {
        AudioAnalysisResult(sourceStart: clip.sourceStart, duration: clip.sourceDuration, sampleRate: 48_000,
            channelCount: 2, frameCount: Int64(clip.sourceDuration.seconds * 48_000), decodedDuration: clip.sourceDuration.seconds,
            peak: 0.5, rms: 0.1, peakDBFS: -6, rmsDBFS: -20, clippingSampleCount: 0, clippingThreshold: 0.999,
            normalizationGainDB: 5, normalizationGain: 1.778, normalizationBoostLimited: false,
            options: AudioAnalysisOptions(silenceThresholdDBFS: -50, minimumSilenceDuration: 0.6),
            silenceRegions: intervals.map { AudioSilenceRegion(start: t($0.0), duration: t($0.1 - $0.0)) })
    }
    static func project() -> Project {
        var p = Project(name: "Silence removal fixture")
        let video = MediaAsset(name: "source", path: "/fixture/source.mov", kind: .video, duration: t(40), width: 320, height: 180, hasAudio: true)
        let music = MediaAsset(name: "music", path: "/fixture/music.wav", kind: .audio, duration: t(40), hasAudio: true)
        p.assets = [video, music]
        var clip = Clip(name: "selected", assetID: video.id, start: t(2), sourceStart: t(4), duration: t(10))
        clip.keyframes = [TransformKeyframe(time: .zero, transform: ClipTransform(x: 0), volume: 0.2), TransformKeyframe(time: t(10), transform: ClipTransform(x: 100), volume: 0.8)]
        p.sequence.tracks[0].clips = [clip, Clip(name: "later", assetID: video.id, start: t(12), duration: t(2))]
        var caption = Clip(name: "원문", start: t(3), duration: t(8), title: Title(text: "안녕하세요 test", fontSize: 42, colorHex: "ABCDEF"))
        caption.connection = ClipConnection(parentID: clip.id, sourceStart: t(5), sourceDuration: t(8), generatedText: "안녕하세요 test")
        caption.captionRole = .original; caption.captionGroupID = clip.id
        caption.captionMetadata = CaptionMetadata(language: "ko", originalLanguage: "ko", originalText: "안녕하세요 test", generatedText: "안녕하세요 test")
        caption.titleAnimation = TitleAnimation(inKind: .fade, outKind: .fade, inSeconds: 0.3, outSeconds: 0.3)
        p.sequence.tracks[2].clips = [caption]
        var translated = try! CaptionTranslationEditing.translated(caption, text: "Hello test", sourceLanguage: "ko", targetLanguage: "en", bilingual: false)
        translated.captionMetadata?.translationRevision = CaptionTranslationTracking.revision(for: caption, language: "ko", recipe: String(repeating: "a", count: 64))
        p.sequence.tracks.append(Track(name: "Translation", kind: .title, clips: [translated]))
        p.sequence.tracks[3].clips = [Clip(name: "bed", assetID: music.id, duration: t(15))]
        p.sequence.markers = [TimelineMarker(time: t(1), name: "before"), TimelineMarker(time: t(4.5), name: "inside"), TimelineMarker(time: t(6), name: "end boundary"), TimelineMarker(time: t(14), name: "after")]
        return p
    }
    static func main() throws {
        setbuf(stdout, nil)
        let output = try ProbeWorkspace.prepare(defaultPath: "Artifacts/SilenceRemovalProbe")
        let p = project(), clip = p.sequence.tracks[0].clips[0]
        try ProjectValidator.validate(p)
        let analysis = result(clip, [(6, 8), (10, 12)])
        let plan = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: analysis, padding: .zero)
        check("Two source intervals map to exact sequence intervals", plan.cuts.map(\.timelineStart) == [t(4), t(8)] && plan.cuts.map(\.timelineEnd) == [t(6), t(10)])
        check("Preview reports four seconds removed without editing source", plan.removedDuration == t(4) && plan.resultingDuration == t(11) && plan.matches(p))
        let none = try plan.applying(to: p, selectedCutIDs: [])
        check("Empty selection is byte-equivalent sequence", none == p.sequence)
        check("Unknown cut ID is rejected", rejected { _ = try plan.applying(to: p, selectedCutIDs: [999]) })
        let after = try plan.applying(to: p, selectedCutIDs: [0, 1])
        let video = after.tracks[0].clips
        check("Video source fragments retain both speech gaps", video.prefix(3).map(\.sourceStart) == [t(4), t(8), t(12)] && video.prefix(3).map(\.duration) == [t(2), t(2), t(2)])
        check("Video and later clip ripple without gaps", video.map(\.start) == [t(2), t(4), t(6), t(8)] && video.last?.duration == t(2))
        check("Music is sliced on the same global cuts", after.tracks[3].clips.map(\.sourceStart) == [.zero, t(6), t(10)] && after.tracks[3].clips.map(\.start) == [.zero, t(4), t(6)] && after.duration == t(11))
        let originals = CaptionQuery.entries(in: after, role: .original).map(\.clip)
        let translations = CaptionQuery.entries(in: after, role: .translation).map(\.clip)
        check("Connected captions split across both cuts", originals.map(\.start) == [t(3), t(4), t(6)] && originals.map(\.duration) == [t(1), t(2), t(1)])
        check("Connected captions retain source anchors", originals.map { $0.connection!.sourceStart } == [t(5), t(8), t(12)] && originals.map { $0.connection!.sourceDuration } == [t(1), t(2), t(1)])
        check("Every caption links to its surviving parent fragment", originals.allSatisfy { c in video.contains { $0.id == c.connection?.parentID && c.start >= $0.start && c.end <= $0.end } })
        check("Translation fragments point to matching original IDs", translations.count == 3 && translations.allSatisfy { translated in originals.contains { $0.id == translated.captionMetadata?.translatedFrom && $0.id == translated.captionMetadata?.translationRevision?.sourceCaptionID && $0.start == translated.start && $0.duration == translated.duration } })
        check("Caption text style and animation clock are retained", originals.allSatisfy { $0.title == p.sequence.tracks[2].clips[0].title } && originals.map { $0.titleAnimation?.timeOffset ?? 0 } == [0, 3, 7])
        check("Translation text is not regenerated", translations.allSatisfy { $0.title?.text == "Hello test" })
        check("Transform and volume animation sample original times", abs(video[1].evaluatedKeyframe(at: t(0.5)).transform.x - clip.evaluatedKeyframe(at: t(4.5)).transform.x) < 0.00001 && abs(video[2].evaluatedKeyframe(at: t(0.5)).volume - clip.evaluatedKeyframe(at: t(8.5)).volume) < 0.00001)
        check("Markers in removed intervals disappear and later markers ripple", after.markers?.map(\.time) == [t(1), t(4), t(10)] && after.markers?.map(\.name) == ["before", "end boundary", "after"])
        var history = EditorHistory(project: p)
        try history.apply(.replaceSequence(after))
        check("Second standard reconciliation does not move or split again", history.project.sequence == after)
        check("Entire multi-cut edit is one Undo", history.memoryUsage.undoCount == 1)
        history.undo(); check("Undo restores every track marker and caption identity", history.project == p && history.memoryUsage.undoCount == 0)
        history.redo(); check("Redo restores exact edited identities", history.project.sequence == after)
        let onlyOne = try plan.applying(to: p, selectedCutIDs: [1])
        check("Unchecked candidates are retained", onlyOne.tracks[0].clips.prefix(2).map(\.duration) == [t(6), t(2)] && onlyOne.duration == t(13))
        var changed = p; changed.sequence.tracks[0].clips[0].name += " edited"
        check("Changed clip makes preview stale", !plan.matches(changed) && rejected { _ = try plan.applying(to: changed, selectedCutIDs: [0]) })
        changed = p; changed.assets[0].path = "/other.mov"
        check("Changed asset makes preview stale", rejected { _ = try plan.applying(to: changed, selectedCutIDs: [0]) })
        changed = p; changed.id = UUID()
        check("Different document makes preview stale", rejected { _ = try plan.applying(to: changed, selectedCutIDs: [0]) })
        var locked = p; locked.sequence.tracks[3].isLocked = true
        let lockedPlan = try SilenceRemoval.makePlan(project: locked, clipID: clip.id, analysis: analysis, padding: .zero)
        check("Affected locked music track refuses entire operation", rejected { _ = try lockedPlan.applying(to: locked, selectedCutIDs: [0]) })
        locked = p; locked.sequence.tracks[2].isLocked = true
        let lockedCaptionPlan = try SilenceRemoval.makePlan(project: locked, clipID: clip.id, analysis: analysis, padding: .zero)
        check("Affected locked linked caption refuses entire operation", rejected { _ = try lockedCaptionPlan.applying(to: locked, selectedCutIDs: [0]) })
        let padded = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: result(clip, [(6.01, 7.99)]), padding: t(0.15))
        check("Padding plus inward snapping preserves both speech margins", padded.cuts[0].sourceStart >= t(6.16) && padded.cuts[0].sourceEnd <= t(7.84) && padded.cuts[0].timelineStart == MediaTime(25, 6) && padded.cuts[0].timelineEnd == MediaTime(47, 6) - t(2))
        let short = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: result(clip, [(6, 6.35)]), padding: t(0.15))
        check("Too-short remainder is not offered", short.cuts.isEmpty)
        let overlap = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: result(clip, [(7, 8), (6, 7.5)]), padding: .zero)
        check("Overlapping unsorted candidates merge without double removal", overlap.cuts.count == 1 && overlap.removedDuration == t(2))
        check("Out-of-source candidate rejected", rejected { _ = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: result(clip, [(3, 5)])) })
        check("Negative padding rejected", rejected { _ = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: analysis, padding: t(-0.1)) })
        check("Zero minimum removal rejected", rejected { _ = try SilenceRemoval.makePlan(project: p, clipID: clip.id, analysis: analysis, minimumRemoval: .zero) })
        var fast = p; fast.sequence.tracks = [p.sequence.tracks[0]]; fast.sequence.tracks[0].clips = [clip]
        fast.sequence.tracks[0].clips[0].playbackRate = PlaybackRate(numerator: 2)
        let fastClip = fast.sequence.tracks[0].clips[0]
        let fastPlan = try SilenceRemoval.makePlan(project: fast, clipID: clip.id, analysis: result(fastClip, [(6.13, 8.19)]))
        check("Double-speed padding stays in source seconds", fastPlan.cuts[0].timelineStart == MediaTime(19, 6) && fastPlan.cuts[0].timelineEnd == t(4) && fastPlan.cuts[0].sourceStart >= t(6.28) && fastPlan.cuts[0].sourceEnd <= t(8.04))
        fast.sequence.frameRate = FrameRate(numerator: 30000, denominator: 1001)
        let ntsc = try SilenceRemoval.makePlan(project: fast, clipID: clip.id, analysis: result(fastClip, [(6.13, 8.19)]))
        let ntscFrames = try ntsc.cuts[0].timelineStart.scaled(numerator: 30000, denominator: 1001)
        check("NTSC cuts land on exact rational output frames", ntscFrames.timescale == 1 && ntsc.cuts[0].sourceStart >= t(6.28) && ntsc.cuts[0].sourceEnd <= t(8.04))
        var trans = p; trans.sequence.tracks[0].clips[1].transition = ClipTransition(kind: .dissolve, duration: t(0.2))
        let transPlan = try SilenceRemoval.makePlan(project: trans, clipID: clip.id, analysis: analysis)
        check("Affected transition refuses rather than silently dropping effect", rejected { _ = try transPlan.applying(to: trans, selectedCutIDs: [0]) })
        var nested = p
        var audio = clip; audio.id = UUID(); audio.name = "separated"; audio.connection = ClipConnection(parentID: clip.id, sourceStart: clip.sourceStart, sourceDuration: clip.sourceDuration)
        nested.sequence.tracks.append(Track(name: "separated", kind: .audio, clips: [audio]))
        nested.sequence.tracks[2].clips[0].connection?.parentID = audio.id
        nested.sequence.tracks[4].clips[0].connection?.parentID = audio.id
        let nestedPlan = try SilenceRemoval.makePlan(project: nested, clipID: clip.id, analysis: analysis, padding: .zero)
        let nestedAfter = try nestedPlan.applying(to: nested, selectedCutIDs: [0, 1])
        let nestedCaptions = CaptionQuery.entries(in: nestedAfter, role: .original).map(\.clip)
        check("Separated audio descendants split without double time mapping", nestedAfter.tracks[5].clips.count == 3 && nestedCaptions.map(\.start) == [t(3), t(4), t(6)] && nestedCaptions.map { $0.connection!.sourceStart } == [t(5), t(8), t(12)])
        var nestedHistory = EditorHistory(project: nested); try nestedHistory.apply(.replaceSequence(nestedAfter))
        check("Nested connections remain idempotent through history", nestedHistory.project.sequence == nestedAfter)
        var allSilent = p; allSilent.sequence.tracks = [Track(name: "silent", kind: .video, clips: [Clip(name: "silent", assetID: p.assets[0].id, duration: t(10))])]
        let silentClip = allSilent.sequence.tracks[0].clips[0]
        let silentPlan = try SilenceRemoval.makePlan(project: allSilent, clipID: silentClip.id, analysis: result(silentClip, [(0, 10)]), padding: .zero)
        check("Deleting every frame refuses with original document intact", rejected { _ = try silentPlan.applying(to: allSilent, selectedCutIDs: [0]) })
        var earlyLocked = p
        earlyLocked.sequence.tracks[3].clips = [Clip(name: "before cuts", assetID: p.assets[1].id, duration: t(1))]
        earlyLocked.sequence.tracks[3].isLocked = true
        let earlyPlan = try SilenceRemoval.makePlan(project: earlyLocked, clipID: clip.id, analysis: analysis, padding: .zero)
        let earlyAfter = try earlyPlan.applying(to: earlyLocked, selectedCutIDs: [0, 1])
        check("Locked track entirely before cuts remains untouched", earlyAfter.tracks[3] == earlyLocked.sequence.tracks[3])
        var inconsistent = p; inconsistent.sequence.tracks[2].clips[0].start = t(3.2)
        let inconsistentPlan = try SilenceRemoval.makePlan(project: inconsistent, clipID: clip.id, analysis: analysis, padding: .zero)
        check("Inconsistent legacy connection refuses silent repair", rejected { _ = try inconsistentPlan.applying(to: inconsistent, selectedCutIDs: [0]) })
        var many = p; many.assets[0].duration = t(2000)
        many.sequence.tracks = [Track(name: "long", kind: .video, clips: [Clip(assetID: many.assets[0].id, duration: t(2000))])]
        let manyClip = many.sequence.tracks[0].clips[0]
        check("More than 500 cuts refuses an unbounded edit", rejected { _ = try SilenceRemoval.makePlan(project: many, clipID: manyClip.id, analysis: result(manyClip, (0...500).map { (Double($0 * 2), Double($0 * 2 + 1)) })) })
        let encoded = try JSONEncoder().encode(history.project)
        let decoded = try JSONDecoder().decode(Project.self, from: encoded)
        try ProjectValidator.validate(decoded)
        check("Edited document survives JSON save reopen", decoded == history.project)
        try encoded.write(to: output.appendingPathComponent("edited.jhcut"))
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("checks.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("SILENCE_REMOVAL_RESULT checks=\(rows.count) failures=\(failures)")
        if failures != 0 { exit(1) }
    }
}
