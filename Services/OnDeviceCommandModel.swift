import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional help from Apple's on-device language model (macOS 26 with Apple Intelligence) for requests the rule
/// parser cannot read. The model only classifies: it picks an operation and copies time/amount/text phrases
/// verbatim from the request. Every phrase must literally occur in the request and is then read by the same
/// deterministic parsers, so the model can never invent a number. Nothing leaves the Mac.
public enum OnDeviceCommandModel {
    public static let operations = ["trimStart", "trimEnd", "cutRange", "keepRange", "split", "marker", "volume", "mute", "speed",
                                    "title", "fadeIn", "fadeOut", "removeFillers", "removeSilence", "findScenes", "findShorts", "seek", "unsupported"]

    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    static let instructions = """
    You classify one request to a video editor. Answer with the single operation that matches it, or "unsupported" if none fits.
    trimStart: remove time at the beginning or intro. trimEnd: remove time at the end or outro. cutRange: remove the part between two times.
    keepRange: keep only the part between two times. split: cut the clip into two at one point in time. marker: add a marker.
    volume: make sound louder or quieter; if the request says something is too loud or too quiet, use volume. mute: turn sound completely off. speed: play faster or slower. title: put new text on screen.
    fadeIn: fade in at the beginning. fadeOut: fade out or darken at the end. removeFillers: remove hesitation words such as um or uh.
    removeSilence: remove silent parts. findScenes: detect scene changes. findShorts: find highlights for short videos. seek: move to a time.
    Requests about changing caption size, colours, photos, effects or anything else are "unsupported".
    target: whose sound the request is about: music (background music), dialogue (voices), selected (the selected clip), all, or none.
    direction: lower, raise or set for volume and speed requests, otherwise none.
    """

    /// The intent for one clause, or nil when the model is unavailable, declines, or answers inconsistently.
    public static func interpret(_ clause: String) async throws -> NLIntent? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return nil }
        let operation = DynamicGenerationSchema(name: "Operation", anyOf: operations)
        let target = DynamicGenerationSchema(name: "Target", anyOf: ["music", "dialogue", "selected", "all", "none"])
        let direction = DynamicGenerationSchema(name: "Direction", anyOf: ["lower", "raise", "set", "none"])
        let root = DynamicGenerationSchema(name: "EditRequest", properties: [
            .init(name: "operation", schema: operation),
            .init(name: "target", schema: target),
            .init(name: "direction", schema: direction),
        ])
        let schema = try GenerationSchema(root: root, dependencies: [])
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: clause, schema: schema, options: GenerationOptions(sampling: .greedy))
        let content = response.content
        let name = try content.value(String.self, forProperty: "operation")
        let targetName = try content.value(String.self, forProperty: "target")
        let directionName = try content.value(String.self, forProperty: "direction")
        return intent(operation: name, target: targetName, direction: directionName, clause: clause)
        #else
        return nil
        #endif
    }

    /// Builds the intent from the model's classification. Times, amounts and on-screen text are always read from the
    /// request itself by the deterministic parsers; an operation that lacks its values is not accepted.
    public static func intent(operation: String, target: String, direction: String, clause: String) -> NLIntent? {
        let request = NLCommandParser.normalized(clause)
        let text = NLCommandParser.quoted(NLCommandParser.preservingCase(clause))
        let unquoted = request.replacingOccurrences(of: #""[^"]*"|'[^']*'"#, with: " ", options: .regularExpression)
        let seconds = NLTimeParser.seconds(in: unquoted)
        let amount = NLAmountParser.factor(in: unquoted)
        let chosen: NLTarget = NLTarget(rawValue: target) ?? .selected
        switch operation {
        case "trimStart": return seconds.count == 1 ? .trimStart(seconds: seconds[0]) : nil
        case "trimEnd": return seconds.count == 1 ? .trimEnd(seconds: seconds[0]) : nil
        case "cutRange": return seconds.count == 2 ? .cutRange(start: min(seconds[0], seconds[1]), end: max(seconds[0], seconds[1])) : nil
        case "keepRange": return seconds.count == 2 ? .keepRange(start: min(seconds[0], seconds[1]), end: max(seconds[0], seconds[1])) : nil
        case "split": return seconds.count <= 1 ? .split(at: seconds.first) : nil
        case "marker": return seconds.count <= 1 ? .marker(at: seconds.first, name: nil) : nil
        case "volume":
            if let amount {
                let absolute = direction == "set" || (amount.percent && direction != "lower" && direction != "raise")
                if amount.percent && !absolute { return .volume(target: chosen, factor: direction == "lower" ? max(0, 1 - amount.value) : 1 + amount.value, absolute: false) }
                return .volume(target: chosen, factor: amount.value, absolute: absolute)
            }
            if direction == "lower" { return .volume(target: chosen, factor: 0.7, absolute: false) }
            if direction == "raise" { return .volume(target: chosen, factor: 1.4, absolute: false) }
            return nil
        case "mute": return .mute(target: chosen)
        case "speed": return amount.map { .speed(factor: $0.value) }
        case "title":
            guard let text, !text.isEmpty else { return nil }
            return .title(text: text, at: seconds.first, duration: 3)
        case "fadeIn": return .fadeIn(seconds: seconds.first ?? 1)
        case "fadeOut": return .fadeOut(seconds: seconds.first ?? 1)
        case "removeFillers": return .removeFillers
        case "removeSilence": return .removeSilence
        case "findScenes": return .findScenes
        case "findShorts": return .findShorts
        case "seek": return seconds.first.map { .seek(to: $0) }
        default: return nil
        }
    }
}
