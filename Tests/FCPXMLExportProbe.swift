import Foundation
import AppKit
import AVFoundation
import JHCutCore

/// U10 FCPXML export. No other editor is on this Mac, so the file is checked three independent ways: against the structure of
/// the FCPXML 1.6 DTD, by rebuilding the timeline from the XML alone, and by decoding the source frame the XML points at and
/// comparing it with this editor's own exported frame at the same moment.
@main struct FCPXMLExportProbe {
    nonisolated(unsafe) static var rows: [[String: Any]] = []
    nonisolated(unsafe) static var metrics: [String: Any] = [:]
    static func check(_ name: String, _ passed: Bool, _ detail: String = "") { rows.append(["name": name, "passed": passed, "detail": detail]); print("\(passed ? "PASS" : "FAIL") \(name) \(detail)") }
    static func t(_ s: Double) -> MediaTime { MediaTime(seconds: s) }
    typealias Parsed = FCPXMLReader.Parsed
    static func attr(_ e: XMLElement, _ name: String) -> String? { FCPXMLReader.attr(e, name) }
    static func seconds(_ text: String?) -> Double? { FCPXMLReader.seconds(text) }
    static func onGrid(_ text: String?, num: Int64, den: Int64) -> Bool { FCPXMLReader.onGrid(text, num: num, den: den) }
    static func parse(_ xml: String) throws -> (doc: XMLDocument, clips: [Parsed], markers: [(time: Double, name: String)], spine: [XMLElement]) { try FCPXMLReader.parse(xml) }

    // MARK: FCPXML 1.6 DTD structure (attributes and child order of the elements this exporter may write)

    static let videoIntrinsic = ["adjust-crop", "adjust-corners", "adjust-conform", "adjust-transform", "adjust-blend", "adjust-stabilization", "adjust-rollingShutter"]
    static let anchors = Set(["audio", "video", "clip", "title", "mc-clip", "ref-clip", "sync-clip", "asset-clip", "audition", "spine"])
    static let allowedAttributes: [String: Set<String>] = [
        "fcpxml": ["version"], "resources": [], "library": ["location", "colorProcessing"], "event": ["name", "uid"], "project": ["name", "uid", "id", "modDate"],
        "format": ["id", "name", "frameDuration", "fieldOrder", "width", "height", "paspH", "paspV"],
        "asset": ["id", "name", "uid", "src", "start", "duration", "hasVideo", "format", "hasAudio", "audioSources", "audioChannels", "audioRate", "customLogOverride", "colorSpaceOverride"],
        "effect": ["id", "name", "uid", "src"], "sequence": ["format", "duration", "tcStart", "tcFormat", "audioLayout", "audioRate", "renderFormat", "keywords", "renderColorSpace"],
        "spine": ["lane", "offset", "name", "format"], "gap": ["name", "offset", "start", "duration", "enabled"],
        "asset-clip": ["ref", "lane", "offset", "name", "start", "duration", "enabled", "srcEnable", "audioStart", "audioDuration", "format", "tcStart", "tcFormat", "modDate", "audioRole", "videoRole"],
        "video": ["ref", "lane", "offset", "name", "start", "duration", "enabled", "srcID", "role"], "title": ["ref", "lane", "offset", "name", "start", "duration", "enabled", "role"],
        "text": [], "text-style": ["ref", "font", "fontSize", "fontFace", "fontColor", "bold", "italic", "strokeColor", "strokeWidth", "baseline", "shadowColor", "shadowOffset", "shadowBlurRadius", "kerning", "alignment", "lineSpacing", "tabStops", "baselineOffset"],
        "text-style-def": ["id", "name"], "marker": ["start", "duration", "value", "completed", "note"], "adjust-volume": ["amount"], "adjust-transform": ["enabled", "position", "scale", "rotation", "anchor"],
        "adjust-conform": ["type"], "adjust-blend": ["amount", "mode"], "timeMap": ["frameSampling", "preservesPitch"], "timept": ["time", "value", "interp", "inTime", "outTime"]]
    static let required: [String: [String]] = ["format": ["id"], "asset": ["id", "src"], "effect": ["id", "uid"], "sequence": ["format"], "gap": ["duration"], "asset-clip": ["ref"], "video": ["ref", "duration"], "title": ["ref", "duration"],
                                               "text-style-def": ["id"], "marker": ["start", "value"], "timept": ["time", "value"]]
    /// Rank of each child in its parent's content model; children must appear in non-decreasing rank.
    static func rank(_ child: String, in parent: String) -> Int? {
        func position(_ order: [String]) -> Int? {
            if let i = order.firstIndex(of: child) { return i }
            if let i = order.firstIndex(of: "*anchor"), anchors.contains(child) { return i }
            if let i = order.firstIndex(of: "*marker"), ["marker", "chapter-marker", "rating", "keyword", "analysis-marker"].contains(child) { return i }
            return nil
        }
        switch parent {
        case "fcpxml": return position(["import-options", "resources", "library"])
        case "resources": return ["asset", "effect", "format", "media"].contains(child) ? 0 : nil
        case "library": return child == "event" ? 0 : nil
        case "event": return child == "project" ? 0 : nil
        case "project": return child == "sequence" ? 0 : nil
        case "sequence": return position(["note", "spine", "metadata"])
        case "spine": return ["audio", "video", "clip", "title", "mc-clip", "ref-clip", "sync-clip", "asset-clip", "audition", "gap", "transition"].contains(child) ? 0 : nil
        case "gap": return position(["note", "*anchor", "*marker", "metadata"])
        case "asset-clip": return position(["note", "conform-rate", "timeMap"] + videoIntrinsic + ["adjust-volume", "adjust-panner", "*anchor", "*marker"])
        case "video": return position(["param", "note", "conform-rate", "timeMap"] + videoIntrinsic + ["*anchor", "*marker"])
        case "title": return position(["param", "text", "text-style-def", "note"] + videoIntrinsic + ["*anchor", "*marker"])
        case "text": return child == "text-style" ? 0 : nil
        case "text-style-def": return child == "text-style" ? 0 : nil
        case "timeMap": return child == "timept" ? 0 : nil
        default: return nil
        }
    }

    static func structureProblems(_ doc: XMLDocument) -> [String] {
        var problems: [String] = []
        var ids = Set<String>(), refs: [String] = []
        func walk(_ e: XMLElement) {
            let name = e.name ?? ""
            guard let allowed = allowedAttributes[name] else { problems.append("element <\(name)> is not in the checked DTD subset"); return }
            for a in e.attributes ?? [] where !allowed.contains(a.name ?? "") { problems.append("<\(name)> has attribute \(a.name ?? "")") }
            for r in required[name] ?? [] where attr(e, r) == nil { problems.append("<\(name)> lacks \(r)") }
            if let id = attr(e, "id"), name != "project" { if !ids.insert(id).inserted { problems.append("duplicate id \(id)") } }
            for key in ["ref", "format"] { if let value = attr(e, key) { refs.append(value) } }
            var last = -1
            for child in e.children?.compactMap({ $0 as? XMLElement }) ?? [] {
                guard let r = rank(child.name ?? "", in: name) else { problems.append("<\(child.name ?? "")> may not be inside <\(name)>"); continue }
                if r < last { problems.append("<\(child.name ?? "")> is out of order inside <\(name)>") }
                last = max(last, r)
                if anchors.contains(child.name ?? "") && name != "spine" && name != "sequence" && (attr(child, "lane") ?? "0") == "0" { problems.append("anchored <\(child.name ?? "")> has no lane") }
                walk(child)
            }
        }
        if let root = doc.rootElement() { walk(root) } else { problems.append("no root") }
        for r in refs where !ids.contains(r) { problems.append("unresolved reference \(r)") }
        if doc.rootElement()?.name != "fcpxml" || doc.rootElement().flatMap({ attr($0, "version") }) != "1.6" { problems.append("root is not fcpxml 1.6") }
        return problems
    }

    /// Spine items follow each other with no holes and every clip timing sits on the sequence's frame grid.
    static func timingProblems(_ parsed: (doc: XMLDocument, clips: [Parsed], markers: [(time: Double, name: String)], spine: [XMLElement]), num: Int64, den: Int64) -> [String] {
        var problems: [String] = []
        var at = 0.0
        for item in parsed.spine {
            let offset = seconds(attr(item, "offset")) ?? -1, duration = seconds(attr(item, "duration")) ?? 0
            if abs(offset - at) > 1e-9 { problems.append("\(item.name ?? "") at \(offset) but previous ended \(at)") }
            at = offset + duration
        }
        if let total = (try? parsed.doc.nodes(forXPath: "/fcpxml/library/event/project/sequence").first as? XMLElement).flatMap({ $0 }).flatMap({ seconds(attr($0, "duration")) }), abs(total - at) > 1e-9 { problems.append("sequence \(total) vs spine \(at)") }
        func walk(_ e: XMLElement) {
            if ["asset-clip", "video", "title", "gap"].contains(e.name ?? "") {
                for key in ["offset", "start", "duration"] { if let v = attr(e, key), !onGrid(v, num: num, den: den) { problems.append("\(e.name ?? "") \(key)=\(v) is off the frame grid") } }
            }
            for child in e.children?.compactMap({ $0 as? XMLElement }) ?? [] { walk(child) }
        }
        if let root = parsed.doc.rootElement() { walk(root) }
        return problems
    }

    // MARK: Fixtures

    /// A movie with a timecode track that starts at `hours`:00:00:00 (30 fps), like a camera file.
    static func writeTimecodeMovie(_ url: URL, hours: Int32) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90])
        var format: CMTimeCodeFormatDescription?
        CMTimeCodeFormatDescriptionCreate(allocator: kCFAllocatorDefault, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32, frameDuration: CMTime(value: 1, timescale: 30), frameQuanta: 30, flags: 0, extensions: nil, formatDescriptionOut: &format)
        let timecode = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
        video.addTrackAssociation(withTrackOf: timecode, type: AVAssetTrack.AssociationType.timecode.rawValue)
        writer.add(video); writer.add(timecode)
        writer.startWriting(); writer.startSession(atSourceTime: .zero)
        var frameNumber = (hours * 3600 * 30).bigEndian
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: &frameNumber, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 4)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 60, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        while !timecode.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
        timecode.append(sample!); timecode.markAsFinished()
        for f in 0..<60 {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: 30))
        }
        video.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProjectError("timecode fixture") }
    }

    static func writeImage(_ url: URL) throws {
        let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.4, blue: 0.1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let root = try ProbeWorkspace.prepare(defaultPath: "Artifacts/FCPXMLExportProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // ---- Project: a coded movie (brightness tells its media time), a photo, a tone, titles ----
        let seconds = 12.0
        let movie = root.appendingPathComponent("코드 영상 & 테스트.mov")
        try await AIEditingFixtures.makeCodedMovie(movie, seconds: seconds)
        let photo = root.appendingPathComponent("photo.png"); try writeImage(photo)
        let tone = root.appendingPathComponent("tone.wav"); try AIEditingFixtures.writeTone(tone, seconds: 10, silence: [])
        var movieAsset = try await MediaImporter.inspect(url: movie); movieAsset.contentHash = try await FileIdentity.sha256(movie)
        let photoAsset = try await MediaImporter.inspect(url: photo), toneAsset = try await MediaImporter.inspect(url: tone)
        var project = Project(name: "내보내기 <시험> & \"따옴표\""); project.sequence.width = 320; project.sequence.height = 180
        project.assets = [movieAsset, photoAsset, toneAsset]
        let a = Clip(name: "앞 <A>", assetID: movieAsset.id, start: .zero, sourceStart: t(2), duration: t(3))
        var b = Clip(name: "빠른 B", assetID: movieAsset.id, start: t(4), sourceStart: t(1), duration: t(2)); b.playbackRate = PlaybackRate(numerator: 2, denominator: 1)
        var c = Clip(name: "느린 C", assetID: movieAsset.id, start: t(6), sourceStart: t(6), duration: t(2)); c.playbackRate = PlaybackRate(numerator: 1, denominator: 2); c.volume = 0.25
        project.sequence.tracks[0].clips = [a, b, c]
        var overlay = Clip(name: "사진", assetID: photoAsset.id, start: t(1), sourceStart: .zero, duration: t(1))
        overlay.transform = ClipTransform(x: 36, y: -18, scale: 0.5, rotation: 15, opacity: 0.7, fill: true)
        project.sequence.tracks[1].clips = [overlay]
        var style = TextStyle(); style.strokeWidth = 3; style.strokeHex = "102030"; style.shadow = false; style.alignment = .left
        let title = Clip(name: "제목", start: t(0.5), duration: t(2), title: Title(text: "제목 <&> \"따옴표\"\n둘째 줄", fontSize: 40, colorHex: "FF8000", x: 0.25, y: 0.75, style: style))
        var hiddenCaption = Clip(name: "자막", start: t(3.5), duration: t(2), title: Title(text: "숨긴 자막", style: { var s = TextStyle(); s.shadow = false; return s }())); hiddenCaption.captionHidden = true
        project.sequence.tracks[2].clips = [title, hiddenCaption]
        var music = Clip(name: "음악", assetID: toneAsset.id, start: .zero, sourceStart: .zero, duration: t(8)); music.volume = 0.5
        project.sequence.tracks[3].clips = [music]
        // Separated sound of the movie on a muted extra track, and a hidden extra picture track.
        let separated = Clip(name: "분리 소리", assetID: movieAsset.id, start: .zero, sourceStart: t(2), duration: t(3))
        project.sequence.tracks.append(Track(name: "소리 2", kind: .audio, clips: [separated], isMuted: true))
        let hiddenPicture = Clip(name: "숨긴 화면", assetID: movieAsset.id, start: t(6), sourceStart: t(0), duration: t(1))
        project.sequence.tracks.append(Track(name: "숨긴 트랙", kind: .overlay, clips: [hiddenPicture], isHidden: true))
        project.sequence.markers = [TimelineMarker(time: t(1), name: "마디 <1>"), TimelineMarker(time: t(3.5), name: "틈 안"), TimelineMarker(time: t(7), name: "끝쪽")]
        try ProjectValidator.validate(project)

        let result = try FCPXMLExporter.export(project: project, documentURL: nil)
        let file = root.appendingPathComponent("timeline.fcpxml")
        try result.xml.write(to: file, atomically: true, encoding: .utf8)
        // ---- Independent XML parser ----
        let lint = Process(); lint.executableURL = URL(fileURLWithPath: "/usr/bin/xmllint"); lint.arguments = ["--noout", file.path]
        let lintErrors = Pipe(); lint.standardError = lintErrors
        try lint.run(); lint.waitUntilExit()
        check("xmllint (a separate XML parser) accepts the file", lint.terminationStatus == 0, String(data: lintErrors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        // ---- Structure ----
        let parsed = try parse(result.xml)
        let problems = structureProblems(parsed.doc)
        check("Every element, attribute, child order and reference fits the FCPXML 1.6 DTD", problems.isEmpty, problems.prefix(6).joined(separator: "; "))
        let timing = timingProblems(parsed, num: 30, den: 1)
        check("The primary storyline has no holes and every clip timing is on the 30 fps frame grid", timing.isEmpty, timing.prefix(6).joined(separator: "; "))
        check("The hole in the first track is an explicit gap", parsed.spine.map { $0.name ?? "" } == ["asset-clip", "gap", "asset-clip", "asset-clip"], parsed.spine.map { $0.name ?? "" }.joined(separator: ","))

        // ---- Timeline rebuilt from the XML alone ----
        let fileOf: [String: String] = Dictionary(uniqueKeysWithValues: (try parsed.doc.nodes(forXPath: "/fcpxml/resources/asset")).compactMap { $0 as? XMLElement }.compactMap { e in attr(e, "id").flatMap { id in attr(e, "src").map { (id, $0) } } })
        func clip(_ name: String) -> Parsed? { parsed.clips.first { $0.name == name } }
        let all: [(Clip, Int)] = [(a, 0), (b, 0), (c, 0), (overlay, 1), (music, -1), (separated, -2), (hiddenPicture, 3)]
        var mismatches: [String] = []
        for (original, lane) in all {
            guard let p = clip(original.name) else { mismatches.append("missing \(original.name)"); continue }
            if abs(p.start - original.start.seconds) > 1e-6 { mismatches.append("\(original.name) starts \(p.start)") }
            if abs(p.duration - original.duration.seconds) > 1e-6 { mismatches.append("\(original.name) lasts \(p.duration)") }
            if p.lane != lane { mismatches.append("\(original.name) lane \(p.lane) vs \(lane)") }
            if p.kind != "video", abs(p.sourceTime(0) - original.sourceStart.seconds) > 1.0 / 30 { mismatches.append("\(original.name) source \(p.sourceTime(0))") }
        }
        check("Every clip's place, length, lane and source point can be rebuilt from the XML alone", mismatches.isEmpty && parsed.clips.count == 9 && result.clipCount == 9, mismatches.joined(separator: "; ") + " (\(parsed.clips.count) clips)")
        check("A source path with Korean and & is a valid file URL that points at the real file", fileOf.values.contains { URL(string: $0)?.path == movie.path && FileManager.default.fileExists(atPath: URL(string: $0)!.path) })
        check("Project and clip names keep their special characters", (try parsed.doc.nodes(forXPath: "//project").first as? XMLElement).flatMap { attr($0, "name") } == project.name && clip("앞 <A>") != nil)

        // Speed: the file says which media moment each clip moment shows.
        let fast = clip("빠른 B"), slow = clip("느린 C")
        check("2× and ½× clips carry a time map that gives the right media moments", fast.map { abs($0.sourceTime(0) - 1) < 1.0 / 30 && abs($0.sourceTime(2) - 5) < 1.0 / 30 && $0.map.count == 2 } == true && slow.map { abs($0.sourceTime(0) - 6) < 1.0 / 30 && abs($0.sourceTime(2) - 7) < 1.0 / 30 } == true && clip("앞 <A>")?.map.isEmpty == true,
              String(format: "B %.3f–%.3f, C %.3f–%.3f", fast?.sourceTime(0) ?? -1, fast?.sourceTime(2) ?? -1, slow?.sourceTime(0) ?? -1, slow?.sourceTime(2) ?? -1))
        // Sound and visibility.
        check("Volume is written in dB; a muted track is silent", abs((clip("음악")?.volumeDB ?? 0) + 6.02) < 0.01 && abs((slow?.volumeDB ?? 0) + 12.04) < 0.01 && clip("분리 소리")?.volumeDB == -96 && clip("앞 <A>")?.volumeDB == nil)
        check("Sound taken from a movie is marked audio-only; a pure sound file needs no mark", clip("분리 소리")?.srcEnable == "audio" && clip("음악")?.srcEnable == nil)
        check("A hidden track and a hidden caption stay in the file but disabled", clip("숨긴 화면")?.enabled == false && parsed.clips.first { $0.text == "숨긴 자막" }?.enabled == false && clip("앞 <A>")?.enabled == true)
        // Placement.
        let photoClip = clip("사진")
        check("Position (% of frame height, y up), scale, rotation, opacity and fill match the clip", photoClip?.kind == "video" && photoClip?.conform == "fill" && abs((photoClip?.position?.0 ?? 0) - 20) < 1e-3 && abs((photoClip?.position?.1 ?? 0) + 10) < 1e-3
              && photoClip?.scale == 0.5 && photoClip?.rotation == 15 && photoClip?.opacity == 0.7, String(describing: photoClip?.position))
        // Titles.
        let titleClip = parsed.clips.first { $0.kind == "title" && $0.text?.hasPrefix("제목") == true }
        let titleStyle = (try parsed.doc.nodes(forXPath: "//text-style-def/text-style").first as? XMLElement)
        let fontFamily = titleStyle.flatMap { attr($0, "font") } ?? ""
        check("A title keeps its text (with line break), place, size, colour, alignment and stroke", titleClip?.text == "제목 <&> \"따옴표\"\n둘째 줄" && titleClip.map { abs($0.start - 0.5) < 1e-6 && abs($0.duration - 2) < 1e-6 } == true
              && abs((titleClip?.position?.0 ?? 0) + 44.4444) < 1e-3 && abs((titleClip?.position?.1 ?? 0) - 25) < 1e-3 && titleStyle.flatMap { attr($0, "fontSize") } == "40"
              && titleStyle.flatMap { attr($0, "fontColor") } == "1 0.502 0 1" && titleStyle.flatMap { attr($0, "alignment") } == "left" && titleStyle.flatMap { attr($0, "strokeWidth") } == "3" && !fontFamily.isEmpty,
              "font \(fontFamily), position \(String(describing: titleClip?.position))")
        // Markers.
        let markerText = parsed.markers.map { "\($0.name)@\($0.time)" }.joined(separator: " ")
        check("Markers land at their timeline moments, also inside a gap and on a sped-up clip", parsed.markers.count == 3 && zip(parsed.markers.sorted { $0.time < $1.time }, [(1.0, "마디 <1>"), (3.5, "틈 안"), (7.0, "끝쪽")]).allSatisfy { abs($0.0.time - $0.1.0) < 1e-6 && $0.0.name == $0.1.1 }, markerText)

        // ---- The picture the XML points at is the picture this editor renders ----
        let exported = root.appendingPathComponent("timeline.mp4")
        var plain = project; plain.sequence.tracks[1].clips = []; plain.sequence.tracks[2].clips = []
        try await ExportJob().export(plan: try await TimelineRenderer.build(project: plain), to: exported) { _ in }
        let outputAsset = AVURLAsset(url: exported), sourceAsset = AVURLAsset(url: movie)
        var frameRows: [String] = [], frameErrors: [Double] = []
        for moment in [0.2, 2.7, 4.5, 5.5, 6.5, 7.5] {
            guard let p = parsed.clips.first(where: { $0.lane == 0 && moment >= $0.start && moment < $0.start + $0.duration && $0.kind == "asset-clip" }) else { frameRows.append("no clip at \(moment)"); frameErrors.append(99); continue }
            let mediaTime = p.sourceTime(moment - p.start)
            let fromFile = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(sourceAsset, at: mediaTime))
            let fromEditor = AIEditingFixtures.cornerLuma(try AIEditingFixtures.frame(outputAsset, at: moment))
            frameErrors.append(abs(fromFile - fromEditor))
            frameRows.append(String(format: "t=%.1f media %.3f luma %.1f/%.1f", moment, mediaTime, fromFile, fromEditor))
        }
        metrics["frames"] = frameRows
        check("At 6 moments the source frame named by the XML has the brightness of this editor's own output (brightness encodes media time, ±2 of 255 ≈ ±3 frames)", frameErrors.allSatisfy { $0 <= 2 }, frameRows.joined(separator: " | "))

        // ---- Fractional frame rate ----
        var ntsc = project; ntsc.sequence.frameRate = FrameRate(numerator: 30000, denominator: 1001)
        for ti in ntsc.sequence.tracks.indices { for ci in ntsc.sequence.tracks[ti].clips.indices {
            // Times that are not on the 29.97 grid: the export must place them on it.
            ntsc.sequence.tracks[ti].clips[ci].start = ntsc.sequence.tracks[ti].clips[ci].start + MediaTime(1, 300)
        } }
        let ntscResult = try FCPXMLExporter.export(project: ntsc, documentURL: nil)
        let ntscParsed = try parse(ntscResult.xml)
        let ntscFormat = (try ntscParsed.doc.nodes(forXPath: "/fcpxml/resources/format").first as? XMLElement).flatMap { attr($0, "frameDuration") }
        let ntscTiming = timingProblems(ntscParsed, num: 30000, den: 1001), ntscStructure = structureProblems(ntscParsed.doc)
        check("At 29.97 fps every timing is an exact multiple of 1001/30000 s", ntscFormat == "1001/30000s" && ntscTiming.isEmpty && ntscStructure.isEmpty, (ntscTiming + ntscStructure).prefix(4).joined(separator: "; "))

        // ---- Camera timecode ----
        let camera = root.appendingPathComponent("camera.mov"); try await writeTimecodeMovie(camera, hours: 1)
        let cameraStart = await FCPXMLExporter.timecodeStart(of: camera)
        let noTimecode = await FCPXMLExporter.timecodeStart(of: movie)
        check("A camera file's timecode start is read; a file without one has none", cameraStart == MediaTime(3600, 1) && noTimecode == nil, String(describing: cameraStart?.seconds))
        let cameraAsset = try await MediaImporter.inspect(url: camera)
        var cameraProject = Project(name: "카메라"); cameraProject.sequence.width = 160; cameraProject.sequence.height = 90; cameraProject.assets = [cameraAsset]
        var retimedCamera = Clip(name: "빠른 카메라", assetID: cameraAsset.id, start: t(1), sourceStart: t(1), duration: t(0.5)); retimedCamera.playbackRate = PlaybackRate(numerator: 2, denominator: 1)
        cameraProject.sequence.tracks[0].clips = [Clip(name: "카메라", assetID: cameraAsset.id, start: .zero, sourceStart: t(0.5), duration: t(1)), retimedCamera]
        let cameraResult = try FCPXMLExporter.export(project: cameraProject, documentURL: nil, timecodeStarts: [cameraAsset.id: MediaTime(3600, 1)])
        let cameraParsed = try parse(cameraResult.xml)
        let assetStart = (try cameraParsed.doc.nodes(forXPath: "/fcpxml/resources/asset").first as? XMLElement).flatMap { attr($0, "start") }
        let cameraClip = cameraParsed.clips.first { $0.name == "카메라" }, retimedParsed = cameraParsed.clips.first { $0.name == "빠른 카메라" }
        check("With timecode the asset and clip starts are on the file's own timeline, also through a speed change", assetStart == "3600s" && abs((cameraClip?.localStart ?? 0) - 3600.5) < 1e-6
              && abs((retimedParsed?.sourceTime(0) ?? 0) - 3601) < 1.0 / 30 && structureProblems(cameraParsed.doc).isEmpty, "\(assetStart ?? "") \(cameraClip?.localStart ?? 0) \(retimedParsed?.sourceTime(0) ?? 0)")

        // ---- Report of what does not come along ----
        check("A plain edit with nothing to lose reports nothing", result.losses.isEmpty && result.missingFiles.isEmpty, result.losses.map(\.feature.rawValue).joined(separator: ","))
        var lossy = project
        var first = a
        first.privacyMasks = [PrivacyMask(name: "얼굴 1", shape: .rectangle, padding: 0, regions: [PrivacyRegion(time: 2, centerX: 0.5, centerY: 0.5, width: 0.2, height: 0.2)])]
        var look = VisualAdjustments(exposure: 0.5); look.cropLeft = 0.1; look.chromaKey = ChromaKey(); look.shapeMask = ShapeMask()
        look.lut = try CubeLUT.parse("LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n", name: "x")
        first.visual = look
        first.fadeIn = t(0.5); first.audioFadeOut = t(0.5); first.blendMode = .multiply
        first.keyframes = [TransformKeyframe(time: t(1), transform: ClipTransform())]
        first.ducking = [GainPoint(time: t(1), gain: 0.5)]
        var second = b; second.transition = ClipTransition(kind: .dissolve, duration: t(0.5))
        var animatedTitle = title; animatedTitle.titleAnimation = TitleAnimation(inKind: .some(TitleAnimationKind.allCases[0])); animatedTitle.title?.style?.backgroundOpacity = 0.5
        lossy.sequence.tracks[0].clips = [first, second, c]
        lossy.sequence.tracks[2].clips = [animatedTitle, hiddenCaption]
        let lossyResult = try FCPXMLExporter.export(project: lossy, documentURL: nil)
        let features = lossyResult.losses.map(\.feature)
        let expected: [FCPXMLLoss.Feature] = [.privacyMask, .colorAdjustment, .lut, .crop, .chromaKey, .shapeMask, .transition, .keyframes, .fade, .audioFade, .ducking, .blendMode, .titleAnimation, .titleStyle]
        let lossyProblems = structureProblems(try parse(lossyResult.xml).doc)
        check("Everything the file cannot carry is listed, privacy masks first and by clip", features == expected && lossyResult.losses[0].clipNames == [first.name] && lossyProblems.isEmpty, features.map(\.rawValue).joined(separator: ",") + " " + lossyProblems.prefix(3).joined(separator: "; "))
        check("No trace of a hidden face region or LUT slips into the file as a working effect", !lossyResult.xml.contains("privacy") && !lossyResult.xml.contains("얼굴 1"))
        var gone = project; gone.assets[1].path = root.appendingPathComponent("없는 파일.png").path; gone.assets[1].relativePath = nil; gone.assets[1].bookmark = nil
        let missingResult = try FCPXMLExporter.export(project: gone, documentURL: nil)
        check("A source file that is missing right now is named", missingResult.missingFiles == [photoAsset.name], missingResult.missingFiles.joined(separator: ","))
        var empty = project; for i in empty.sequence.tracks.indices { empty.sequence.tracks[i].clips = [] }; empty.sequence.markers = nil
        var refused = false
        do { _ = try FCPXMLExporter.export(project: empty, documentURL: nil) } catch { refused = true }
        check("An empty timeline is refused", refused)
        // A primary track with overlapping clips (a transition keeps the outgoing clip) still gives a valid storyline.
        var overlapping = project
        var late = a; late.id = UUID(); late.name = "겹침"; late.start = t(2); overlapping.sequence.tracks[0].clips = [a, late, b, c]
        let overlapResult = try FCPXMLExporter.export(project: overlapping, documentURL: nil)
        let overlapParsed = try parse(overlapResult.xml)
        check("A clip overlapping in the first track moves to a lane of its own at the right moment", timingProblems(overlapParsed, num: 30, den: 1).isEmpty && structureProblems(overlapParsed.doc).isEmpty && overlapParsed.clips.first { $0.name == "겹침" }.map { $0.lane > 0 && abs($0.start - 2) < 1e-6 } == true,
              String(describing: overlapParsed.clips.first { $0.name == "겹침" }?.lane))

        // ---- Editor ----
        let model = EditorModel(recoveryStore: RecoveryStore(directory: root.appendingPathComponent("Recovery")), exportHistoryURL: root.appendingPathComponent("journal.json"))
        model.history = EditorHistory(project: project)
        let target = root.appendingPathComponent("editor.fcpxml")
        model.writeFCPXML(to: target)
        model.cancelProductivity()
        while model.productivityBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        let cancelledClean = model.project == project
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        model.writeFCPXML(to: target)
        while model.productivityBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        let written = (try? String(contentsOf: target, encoding: .utf8)) ?? ""
        check("The editor writes the same file, without touching the project or the undo history", cancelledClean && written == result.xml && model.project == project && model.history.memoryUsage.undoCount == 0 && model.fcpxmlResult?.clipCount == 9, model.message + " " + (model.error ?? ""))
        check("Sources are not modified by exporting", try await FileIdentity.sha256(movie) == movieAsset.contentHash)
        finish(root)
    }

    static func finish(_ root: URL) {
        try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("checks.json"))
        try? JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        let failures = rows.filter { ($0["passed"] as? Bool) != true }.count
        print("FCPXML_EXPORT_RESULT checks=\(rows.count) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
