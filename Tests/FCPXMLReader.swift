import Foundation

/// Reads an FCPXML file back with nothing from the exporter: used to check what the file really says.
enum FCPXMLReader {
    static func seconds(_ text: String?) -> Double? {
        guard var value = text, value.hasSuffix("s") else { return nil }
        value.removeLast()
        let parts = value.split(separator: "/")
        if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b != 0 { return a / b }
        return parts.count == 1 ? Double(parts[0]) : nil
    }
    /// Whole frames of `frameDuration` (n/d) exactly, in integers.
    static func onGrid(_ text: String?, num: Int64, den: Int64) -> Bool {
        guard var value = text, value.hasSuffix("s") else { return false }
        value.removeLast()
        let parts = value.split(separator: "/")
        guard let a = Int64(parts[0]) else { return false }
        let b = parts.count == 2 ? (Int64(parts[1]) ?? 0) : 1
        guard b > 0 else { return false }
        return (a * num) % (b * den) == 0
    }

    struct Parsed {
        let kind: String, ref: String?, name: String, lane: Int, enabled: Bool
        let start: Double, localStart: Double, duration: Double
        let map: [(time: Double, value: Double)]
        let volumeDB: Double?, srcEnable: String?, text: String?, conform: String?, position: (Double, Double)?, scale: Double?, rotation: Double?, opacity: Double?
        /// Media time at a moment `local` seconds into this clip.
        func sourceTime(_ local: Double) -> Double {
            let at = localStart + local
            guard map.count >= 2 else { return at }
            let a = map[0], b = map[map.count - 1]
            return a.value + (at - a.time) / (b.time - a.time) * (b.value - a.value)
        }
    }

    static func attr(_ e: XMLElement, _ name: String) -> String? { e.attribute(forName: name)?.stringValue }

    static func parse(_ xml: String) throws -> (doc: XMLDocument, clips: [Parsed], markers: [(time: Double, name: String)], spine: [XMLElement]) {
        let doc = try XMLDocument(xmlString: xml)
        let spine = (try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/*")).compactMap { $0 as? XMLElement }
        var clips: [Parsed] = [], markers: [(time: Double, name: String)] = []
        func make(_ e: XMLElement, start: Double) -> Parsed {
            let children = e.children?.compactMap { $0 as? XMLElement } ?? []
            let map = children.first { $0.name == "timeMap" }?.children?.compactMap { $0 as? XMLElement }.map { (time: seconds(attr($0, "time")) ?? 0, value: seconds(attr($0, "value")) ?? 0) } ?? []
            let volume = children.first { $0.name == "adjust-volume" }.flatMap { attr($0, "amount") }.flatMap { Double($0.replacingOccurrences(of: "dB", with: "")) }
            let transform = children.first { $0.name == "adjust-transform" }
            let position = transform.flatMap { attr($0, "position") }.map { $0.split(separator: " ").compactMap { Double($0) } }.flatMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
            let scale = transform.flatMap { attr($0, "scale") }.flatMap { $0.split(separator: " ").first }.flatMap { Double($0) }
            let text = children.first { $0.name == "text" }?.stringValue
            return Parsed(kind: e.name ?? "", ref: attr(e, "ref"), name: attr(e, "name") ?? "", lane: attr(e, "lane").flatMap { Int($0) } ?? 0, enabled: attr(e, "enabled") != "0",
                          start: start, localStart: seconds(attr(e, "start")) ?? 0, duration: seconds(attr(e, "duration")) ?? 0, map: map, volumeDB: volume, srcEnable: attr(e, "srcEnable"), text: text,
                          conform: children.first { $0.name == "adjust-conform" }.flatMap { attr($0, "type") }, position: position, scale: scale, rotation: transform.flatMap { attr($0, "rotation") }.flatMap { Double($0) },
                          opacity: children.first { $0.name == "adjust-blend" }.flatMap { attr($0, "amount") }.flatMap { Double($0) })
        }
        for item in spine {
            let parentOffset = seconds(attr(item, "offset")) ?? 0, parentLocal = seconds(attr(item, "start")) ?? 0
            if item.name != "gap" { clips.append(make(item, start: parentOffset)) }
            for child in item.children?.compactMap({ $0 as? XMLElement }) ?? [] {
                if ["asset-clip", "video", "title"].contains(child.name ?? "") {
                    clips.append(make(child, start: parentOffset + (seconds(attr(child, "offset")) ?? 0) - parentLocal))
                } else if child.name == "marker" {
                    markers.append((parentOffset + (seconds(attr(child, "start")) ?? 0) - parentLocal, attr(child, "value") ?? ""))
                }
            }
        }
        return (doc, clips, markers, spine)
    }

}
