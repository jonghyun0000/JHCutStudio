import Foundation
import CoreImage

/// Word-highlight captions (2026-11-08): for one caption in one render plan, which word is being spoken
/// at a clip-local time and the title raster with that word in `TextStyle.highlightHex`. Measured word
/// times come from the recogniser (`Clip.wordTiming`); without them the words are timed by length.
final class TitleWordHighlighter: @unchecked Sendable {
    let title: Title
    let canvas: CGSize
    let spans: [CaptionWordSpan]
    /// Unique per plan, so a rebuilt plan (edited text or style) never reuses an older raster.
    let key = UUID().uuidString
    init?(clip: Clip, canvas: CGSize) {
        guard let title = clip.title, title.style?.highlightHex != nil, canvas.width >= 1, canvas.height >= 1 else { return nil }
        let spans = CaptionWordHighlight.spans(text: title.text, timing: clip.wordTiming, duration: clip.duration.seconds)
        guard !spans.isEmpty else { return nil }
        self.title = title; self.canvas = canvas; self.spans = spans
    }
    /// nil before the first word starts (the plain title is shown) or if the raster cannot be made.
    func image(atLocal seconds: Double) -> CIImage? {
        guard seconds.isFinite, let index = CaptionWordHighlight.activeIndex(spans, at: seconds) else { return nil }
        let id = key + "#" + String(index)
        if let cached = TitleHighlightCache.shared.image(for: id) { return cached }
        let span = spans[index]
        guard let image = try? TitleRasterizer.image(title: title, size: canvas, highlight: NSRange(location: span.location, length: span.length)) else { return nil }
        TitleHighlightCache.shared.store(image, for: id, bytes: Int(canvas.width) * Int(canvas.height) * 4)
        return image
    }
}

/// Process-wide least-recently-used store of highlighted caption rasters, bounded by bytes
/// (each raster is a full-canvas RGBA image).
final class TitleHighlightCache: @unchecked Sendable {
    static let shared = TitleHighlightCache(limit: 192 << 20)
    let limit: Int
    private let lock = NSLock()
    private var entries: [String: (image: CIImage, bytes: Int)] = [:]
    private var order: [String] = []
    private var total = 0
    init(limit: Int) { self.limit = limit }
    func image(for key: String) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        if let index = order.lastIndex(of: key) { order.remove(at: index) }
        order.append(key)
        return entry.image
    }
    func store(_ image: CIImage, for key: String, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        if let old = entries[key] { total -= old.bytes; order.removeAll { $0 == key } }
        entries[key] = (image, bytes); order.append(key); total += bytes
        while total > limit, order.count > 1 {
            let oldest = order.removeFirst()
            total -= entries.removeValue(forKey: oldest)?.bytes ?? 0
        }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}
