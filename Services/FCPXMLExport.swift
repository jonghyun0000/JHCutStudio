import Foundation
import AVFoundation
import CoreText

// MARK: - FCPXML export (U10, 2026-11-01)
//
// Writes the active sequence as an FCPXML 1.6 file (the last version whose DTD Apple publishes in full; newer Final Cut
// Pro versions and DaVinci Resolve read older versions) so an edit can continue in another editor. The first video track
// is the primary storyline, every other clip is anchored on its own lane. Exported: cuts, source ranges, constant speed,
// position/scale/rotation/fit-fill, opacity, volume, titles with font/size/colour/alignment/stroke, markers, and
// hidden/muted tracks. What FCPXML cannot carry from here is listed in the report and never dropped silently — most
// importantly privacy masks: faces hidden here are visible in the other editor.
//
// Verified against the DTD's structure and by decoding the source frames the file points at (Tests/FCPXMLExportProbe).
// No Final Cut Pro or Resolve was available when this was written, so importing into them has not been tried.

public struct FCPXMLLoss: Equatable, Sendable, Identifiable {
    public enum Feature: String, CaseIterable, Sendable {
        case privacyMask, colorAdjustment, lut, crop, chromaKey, shapeMask, stabilization, transition, keyframes, fade, audioFade, ducking, blendMode, titleAnimation, titleStyle
    }
    public let feature: Feature
    public let clipNames: [String]
    public var id: String { feature.rawValue }
}

public struct FCPXMLExportResult: Equatable, Sendable {
    public let xml: String
    public let losses: [FCPXMLLoss]
    /// Source files that could not be found right now; the other editor would show them as missing.
    public let missingFiles: [String]
    public let clipCount: Int
}

public enum FCPXMLExporter {
    public static let version = "1.6"
    static let basicTitleUID = ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"

    /// Timeline position of an element in the primary storyline.
    private final class SpineItem {
        let offset: Int64, duration: Int64, localStart: Int64
        let open: String, close: String, body: String
        var anchored: [String] = []
        var markers: [String] = []
        init(offset: Int64, duration: Int64, localStart: Int64, open: String, close: String, body: String) {
            self.offset = offset; self.duration = duration; self.localStart = localStart; self.open = open; self.close = close; self.body = body
        }
    }

    /// `timecodeStarts`: where each asset's own timeline begins (camera files with a timecode track); see `timecodeStart(of:)`.
    public static func export(project: Project, documentURL: URL?, timecodeStarts: [UUID: MediaTime] = [:]) throws -> FCPXMLExportResult {
        let sequence = project.sequence
        let rate = sequence.frameRate
        let visible = sequence.tracks.flatMap(\.clips)
        guard !visible.isEmpty else { throw ProjectError("내보낼 클립이 없습니다.") }
        let num = Int64(rate.numerator), den = Int64(rate.denominator)

        // Rational helpers. Every timeline value is a whole number of sequence frames.
        func frames(_ time: MediaTime) -> Int64 {
            let a = time.value * num * 2 + Int64(time.timescale) * den, b = Int64(time.timescale) * den * 2
            return a >= 0 ? a / b : -((-a + b - 1) / b)
        }
        func text(_ time: MediaTime) -> String {
            if time.value == 0 { return "0s" }
            return time.timescale == 1 ? "\(time.value)s" : "\(time.value)/\(time.timescale)s"
        }
        func frameText(_ f: Int64) -> String { text(MediaTime(f * den, Int32(num))) }

        var resources: [String] = []
        var nextResource = 1
        func resourceID() -> String { defer { nextResource += 1 }; return "r\(nextResource)" }
        let sequenceFormat = resourceID()
        resources.append("<format id=\"\(sequenceFormat)\" frameDuration=\"\(frameText(1))\" width=\"\(sequence.width)\" height=\"\(sequence.height)\"/>")

        // Assets used by this sequence, in first-use order.
        var assetIDs: [UUID: String] = [:]
        var missing: [String] = []
        let assetsByID = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for clip in visible {
            guard let id = clip.assetID, assetIDs[id] == nil, let asset = assetsByID[id] else { continue }
            let url = asset.resolvedURL(relativeTo: documentURL)
            if !FileManager.default.fileExists(atPath: url.path) { missing.append(asset.name) }
            let ref = resourceID()
            assetIDs[id] = ref
            var attributes = "id=\"\(ref)\" name=\"\(escape(asset.name))\" src=\"\(escape(url.absoluteString))\""
            switch asset.kind {
            case .image:
                let format = resourceID()
                resources.append("<format id=\"\(format)\" name=\"FFVideoFormatRateUndefined\" width=\"\(asset.width)\" height=\"\(asset.height)\"/>")
                attributes += " start=\"0s\" duration=\"0s\" hasVideo=\"1\" format=\"\(format)\""
            case .video:
                attributes += " start=\"\(text(timecodeStarts[id] ?? .zero))\" duration=\"\(text(asset.duration))\" hasVideo=\"1\""
                if asset.hasAudio { attributes += " hasAudio=\"1\" audioSources=\"1\"" }
            case .audio:
                attributes += " start=\"\(text(timecodeStarts[id] ?? .zero))\" duration=\"\(text(asset.duration))\" hasAudio=\"1\" audioSources=\"1\""
            }
            resources.append("<asset \(attributes)/>")
        }
        let titleEffect: String? = visible.contains { $0.title != nil } ? resourceID() : nil
        if let titleEffect { resources.append("<effect id=\"\(titleEffect)\" name=\"Basic Title\" uid=\"\(basicTitleUID)\"/>") }

        // What cannot be carried, per clip.
        var lostClips: [FCPXMLLoss.Feature: [String]] = [:]
        func lost(_ feature: FCPXMLLoss.Feature, _ clip: Clip) { lostClips[feature, default: []].append(clip.name) }
        func collectLosses(_ clip: Clip) {
            if clip.privacyMasks?.isEmpty == false { lost(.privacyMask, clip) }
            if let v = clip.visual {
                if v.exposure != 0 || v.contrast != 1 || v.saturation != 1 || v.temperature != nil || v.tint != nil || v.shadows != nil || v.highlights != nil { lost(.colorAdjustment, clip) }
                if v.lut != nil { lost(.lut, clip) }
                if v.cropLeft != 0 || v.cropRight != 0 || v.cropTop != 0 || v.cropBottom != 0 { lost(.crop, clip) }
                if v.chromaKey != nil || v.greenScreen != nil { lost(.chromaKey, clip) }
                if v.shapeMask != nil || v.ellipseMask == true { lost(.shapeMask, clip) }
            }
            if clip.stabilization != nil { lost(.stabilization, clip) }
            if clip.transition != nil { lost(.transition, clip) }
            if clip.keyframes?.isEmpty == false { lost(.keyframes, clip) }
            if clip.fadeIn != nil || clip.fadeOut != nil { lost(.fade, clip) }
            if clip.audioFadeIn != nil || clip.audioFadeOut != nil { lost(.audioFade, clip) }
            if clip.ducking?.isEmpty == false { lost(.ducking, clip) }
            if clip.blendMode != nil { lost(.blendMode, clip) }
            if clip.titleAnimation?.isEmpty == false { lost(.titleAnimation, clip) }
            if let style = clip.title?.style, style.backgroundOpacity > 0 || style.shadow { lost(.titleStyle, clip) }
        }

        var textStyleIndex = 0
        var fontCache: [String: String] = [:]
        func font(_ name: String) -> String {
            if let known = fontCache[name] { return known }
            let attributes = fontAttributes(name)
            fontCache[name] = attributes
            return attributes
        }
        /// Opening tag (without lane/offset), closing tag and intrinsic children of one clip; `start` is its local timeline start in frames.
        func element(for clip: Clip, track: Track, lane: Int?, offsetText: String, startFrame: Int64, durationFrames: Int64) -> (open: String, close: String, body: String)? {
            var attributes = lane.map { "lane=\"\($0)\" " } ?? ""
            attributes += "offset=\"\(offsetText)\" name=\"\(escape(clip.name))\" start=\"\(frameText(startFrame))\" duration=\"\(frameText(durationFrames))\""
            var disabled = track.isHidden
            var transformChildren: [String] = []
            if track.kind != .audio {
                if clip.title == nil && clip.transform.fill { transformChildren.append("<adjust-conform type=\"fill\"/>") }
                let t = clip.transform
                var position = (t.x, t.y)
                if let title = clip.title { position = ((title.x - 0.5) * Double(sequence.width), (title.y - 0.5) * Double(sequence.height)) }
                var parts: [String] = []
                if position.0 != 0 || position.1 != 0 { parts.append("position=\"\(number(position.0 / Double(sequence.height) * 100)) \(number(position.1 / Double(sequence.height) * 100))\"") }
                if clip.title == nil && t.scale != 1 { parts.append("scale=\"\(number(t.scale)) \(number(t.scale))\"") }
                if clip.title == nil && t.rotation != 0 { parts.append("rotation=\"\(number(t.rotation))\"") }
                if !parts.isEmpty { transformChildren.append("<adjust-transform \(parts.joined(separator: " "))/>") }
                if t.opacity != 1 { transformChildren.append("<adjust-blend amount=\"\(number(t.opacity))\"/>") }
            }
            func volumeChild(_ asset: MediaAsset) -> String? {
                guard asset.kind == .audio || asset.hasAudio else { return nil }
                let volume = track.isMuted ? 0 : clip.volume
                guard volume != 1 else { return nil }
                return "<adjust-volume amount=\"\(volume <= 0 ? "-96" : number(20 * log10(volume)))dB\"/>"
            }
            if let title = clip.title {
                guard let titleEffect else { return nil }
                if clip.captionHidden == true { disabled = true }
                textStyleIndex += 1
                let styleID = "ts\(textStyleIndex)"
                var styleAttributes = font(title.fontName) + " fontSize=\"\(number(title.fontSize))\" fontColor=\"\(colorText(title.colorHex, alpha: 1))\" alignment=\"\((title.style?.alignment ?? .center).rawValue)\""
                if let style = title.style, style.strokeWidth > 0 { styleAttributes += " strokeColor=\"\(colorText(style.strokeHex, alpha: 1))\" strokeWidth=\"\(number(style.strokeWidth))\"" }
                let children = ["<text><text-style ref=\"\(styleID)\">\(escape(title.text))</text-style></text>", "<text-style-def id=\"\(styleID)\"><text-style \(styleAttributes)/></text-style-def>"] + transformChildren
                let name = escape(String(title.text.prefix(40)))
                let head = (lane.map { "lane=\"\($0)\" " } ?? "") + "offset=\"\(offsetText)\" name=\"\(name)\" start=\"\(frameText(startFrame))\" duration=\"\(frameText(durationFrames))\"" + (disabled ? " enabled=\"0\"" : "")
                return ("<title ref=\"\(titleEffect)\" \(head)>", "</title>", children.joined())
            }
            guard let id = clip.assetID, let asset = assetsByID[id], let ref = assetIDs[id] else { return nil }
            if disabled { attributes += " enabled=\"0\"" }
            if asset.kind == .image {
                return ("<video ref=\"\(ref)\" \(attributes)>", "</video>", transformChildren.joined())
            }
            var children: [String] = []
            let rate = clip.playbackRate ?? PlaybackRate()
            if rate.multiplier != 1 {
                // time = the clip's time after the change, value = the original media time (FCPXML timept).
                let origin = timecodeStarts[id] ?? .zero, endValue = origin + asset.duration
                func adjusted(_ time: MediaTime) -> MediaTime { (try? time.scaled(numerator: rate.denominator, denominator: rate.numerator)) ?? MediaTime(seconds: time.seconds / rate.multiplier) }
                let first = adjusted(origin), last = adjusted(endValue)
                children.append("<timeMap><timept time=\"\(text(first))\" value=\"\(text(origin))\" interp=\"linear\"/><timept time=\"\(text(last))\" value=\"\(text(endValue))\" interp=\"linear\"/></timeMap>")
            }
            children += transformChildren
            if let volume = volumeChild(asset) { children.append(volume) }
            if track.kind == .audio && asset.kind == .video { attributes += " srcEnable=\"audio\"" }
            return ("<asset-clip ref=\"\(ref)\" \(attributes)>", "</asset-clip>", children.joined())
        }

        /// Local timeline start of a clip, in frames: where its first frame sits in the asset's (speed-changed) timeline.
        func localStart(_ clip: Clip) -> Int64 {
            guard clip.title == nil, let id = clip.assetID, assetsByID[id]?.kind != .image else { return 0 }
            let source = (timecodeStarts[id] ?? .zero) + clip.sourceStart
            let rate = clip.playbackRate ?? PlaybackRate()
            return frames((try? source.scaled(numerator: rate.denominator, denominator: rate.numerator)) ?? source)
        }

        // Primary storyline: the first video track; anything overlapping there is anchored like the other tracks.
        let primaryIndex = sequence.tracks.firstIndex { $0.kind == .video }
        var spine: [SpineItem] = []
        var cursor: Int64 = 0
        var extras: [(track: Track, clip: Clip)] = []
        var clipCount = 0
        if let primaryIndex {
            let track = sequence.tracks[primaryIndex]
            for clip in track.clips.sorted(by: { $0.start < $1.start }) {
                let begin = frames(clip.start), end = max(begin + 1, frames(clip.end))
                guard begin >= cursor else { extras.append((track, clip)); continue }
                if begin > cursor { spine.append(gap(offset: cursor, duration: begin - cursor, text: frameText)) }
                let start = localStart(clip)
                guard let parts = element(for: clip, track: track, lane: nil, offsetText: frameText(begin), startFrame: start, durationFrames: end - begin) else { continue }
                collectLosses(clip); clipCount += 1
                spine.append(SpineItem(offset: begin, duration: end - begin, localStart: start, open: parts.open, close: parts.close, body: parts.body))
                cursor = end
            }
        }
        // Other tracks: lanes above for pictures and titles, below for sound.
        var laneUp = 0, laneDown = 0
        var laneOf: [UUID: Int] = [:]
        for (index, track) in sequence.tracks.enumerated() where index != primaryIndex {
            if track.kind == .audio { laneDown -= 1; laneOf[track.id] = laneDown } else { laneUp += 1; laneOf[track.id] = laneUp }
        }
        // Overlapping clips of the primary track get a lane of their own, above the others.
        let overflowLane = laneUp + 1
        var others: [(track: Track, clip: Clip, lane: Int)] = extras.map { ($0.track, $0.clip, overflowLane) }
        for (index, track) in sequence.tracks.enumerated() where index != primaryIndex {
            for clip in track.clips.sorted(by: { $0.start < $1.start }) { others.append((track, clip, laneOf[track.id] ?? 1)) }
        }
        let total = max(cursor, others.map { frames($0.clip.end) }.max() ?? 0, (sequence.markers ?? []).map { frames($0.time) + 1 }.max() ?? 0)
        if total > cursor { spine.append(gap(offset: cursor, duration: total - cursor, text: frameText)) }
        func covering(_ frame: Int64) -> SpineItem? { spine.first { frame >= $0.offset && frame < $0.offset + $0.duration } ?? spine.last }
        for (track, clip, lane) in others {
            let begin = frames(clip.start), end = max(begin + 1, frames(clip.end))
            guard let parent = covering(begin) else { continue }
            let offset = parent.localStart + (begin - parent.offset)
            guard let parts = element(for: clip, track: track, lane: lane, offsetText: frameText(offset), startFrame: localStart(clip), durationFrames: end - begin) else { continue }
            collectLosses(clip); clipCount += 1
            parent.anchored.append(parts.open + parts.body + parts.close)
        }
        for marker in (sequence.markers ?? []).sorted(by: { $0.time < $1.time }) {
            let at = frames(marker.time)
            guard let parent = covering(at) else { continue }
            parent.markers.append("<marker start=\"\(frameText(parent.localStart + (at - parent.offset)))\" duration=\"\(frameText(1))\" value=\"\(escape(marker.name))\"/>")
        }

        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n<fcpxml version=\"\(version)\">\n<resources>\n"
        xml += resources.joined(separator: "\n")
        xml += "\n</resources>\n<library>\n<event name=\"JH CUT Studio\">\n<project name=\"\(escape(project.name))\">\n"
        xml += "<sequence format=\"\(sequenceFormat)\" duration=\"\(frameText(total))\" tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n<spine>\n"
        for item in spine { xml += item.open + item.body + item.anchored.joined() + item.markers.joined() + item.close + "\n" }
        xml += "</spine>\n</sequence>\n</project>\n</event>\n</library>\n</fcpxml>\n"
        // A file another program must read: never hand back anything that does not parse.
        _ = try XMLDocument(xmlString: xml)
        let losses = FCPXMLLoss.Feature.allCases.compactMap { feature in lostClips[feature].map { FCPXMLLoss(feature: feature, clipNames: $0) } }
        return FCPXMLExportResult(xml: xml, losses: losses, missingFiles: missing, clipCount: clipCount)
    }

    private static func gap(offset: Int64, duration: Int64, text: (Int64) -> String) -> SpineItem {
        SpineItem(offset: offset, duration: duration, localStart: 0, open: "<gap name=\"Gap\" offset=\"\(text(offset))\" start=\"0s\" duration=\"\(text(duration))\">", close: "</gap>", body: "")
    }

    /// The start of a file's own timeline, if it has a timecode track (camera files often do); nil otherwise.
    public static func timecodeStart(of url: URL) async -> MediaTime? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        // The reader hands out empty marker buffers before the real sample.
        var found: CMSampleBuffer?
        while let next = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(next) > 0, CMSampleBufferGetDataBuffer(next) != nil { found = next; break }
        }
        guard let sample = found, let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionGetMediaSubType(format) == kCMTimeCodeFormatType_TimeCode32 else { return nil }
        var raw: Int32 = 0
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &raw) == noErr else { return nil }
        let frameDuration = CMTimeCodeFormatDescriptionGetFrameDuration(format)
        guard frameDuration.timescale > 0, frameDuration.value > 0 else { return nil }
        let frame = Int64(Int32(bigEndian: raw))
        return MediaTime(frame * frameDuration.value, frameDuration.timescale)
    }

    // MARK: Text

    /// XML text and attribute value; control characters XML 1.0 forbids are dropped.
    static func escape(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default:
                if scalar.value < 0x20 && scalar != "\n" && scalar != "\t" && scalar != "\r" { continue }
                if scalar.value == 0xFFFE || scalar.value == 0xFFFF { continue }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func number(_ value: Double) -> String {
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    static func colorText(_ hex: String, alpha: Double) -> String {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = Int(digits, radix: 16) else { return "1 1 1 \(number(alpha))" }
        return "\(number(Double((value >> 16) & 255) / 255)) \(number(Double((value >> 8) & 255) / 255)) \(number(Double(value & 255) / 255)) \(number(alpha))"
    }

    /// FCPXML names a font by family and face; the project stores a PostScript name.
    static func fontAttributes(_ postScriptName: String) -> String {
        let font = CTFontCreateWithName(postScriptName as CFString, 12, nil)
        let family = CTFontCopyFamilyName(font) as String
        let face = CTFontCopyName(font, kCTFontStyleNameKey).map { $0 as String }
        return "font=\"\(escape(family))\"" + (face.map { " fontFace=\"\(escape($0))\"" } ?? "")
    }
}
