import Foundation

// MARK: - Privacy masks: mosaic / blur that follow faces or a chosen region (U6, 2026-10-31)

public enum PrivacyEffect: String, Codable, CaseIterable, Sendable {
    case mosaic, blur, solid
    public var label: String {
        switch self { case .mosaic: return "모자이크"; case .blur: return "흐림"; case .solid: return "검은 가림" }
    }
}

/// Where the hidden region is at one moment. Centre and size are fractions of the oriented, uncropped source picture
/// (origin at the lower left, like `ShapeMask`); `time` is the absolute source time in seconds.
public struct PrivacyRegion: Codable, Equatable, Sendable {
    public var time: Double
    public var centerX: Double
    public var centerY: Double
    public var width: Double
    public var height: Double
    public init(time: Double, centerX: Double, centerY: Double, width: Double, height: Double) {
        self.time = time; self.centerX = centerX; self.centerY = centerY; self.width = width; self.height = height
    }
}

/// One hidden region of a clip. A single region is a fixed area for the whole clip; several regions form a path that is
/// interpolated while neighbouring samples are at most `holdSeconds` apart, and is absent elsewhere (a face that left).
public struct PrivacyMask: Codable, Equatable, Identifiable, Sendable {
    public var version: Int
    public var id: UUID
    public var name: String
    public var effect: PrivacyEffect
    /// 0…1: block size (mosaic) or blur radius relative to the region.
    public var strength: Double
    public var shape: ShapeMaskKind
    /// Extra margin around the region as a fraction of its size (faces are detected tightly).
    public var padding: Double
    public var enabled: Bool
    public var holdSeconds: Double
    public var regions: [PrivacyRegion]

    public init(id: UUID = UUID(), name: String, effect: PrivacyEffect = .mosaic, strength: Double = 0.6, shape: ShapeMaskKind = .ellipse,
                padding: Double = 0.25, enabled: Bool = true, holdSeconds: Double = 0.35, regions: [PrivacyRegion]) {
        version = 1; self.id = id; self.name = name; self.effect = effect; self.strength = strength; self.shape = shape
        self.padding = padding; self.enabled = enabled; self.holdSeconds = holdSeconds; self.regions = regions
    }

    public static let maximumRegions = 200_000

    public var validationProblem: String? {
        guard version == 1 else { return "지원하지 않는 가림 영역 버전입니다." }
        guard !regions.isEmpty, regions.count <= Self.maximumRegions else { return "가림 영역의 위치 정보가 없거나 너무 많습니다." }
        guard [strength, padding, holdSeconds].allSatisfy(\.isFinite), (0...1).contains(strength), (0...1).contains(padding), (0.05...10).contains(holdSeconds) else {
            return "가림 강도·여유·연결 시간이 범위를 벗어났습니다."
        }
        var previous = -Double.infinity
        for region in regions {
            guard [region.time, region.centerX, region.centerY, region.width, region.height].allSatisfy(\.isFinite), region.time >= 0,
                  (-0.5...1.5).contains(region.centerX), (-0.5...1.5).contains(region.centerY), (0.005...2).contains(region.width), (0.005...2).contains(region.height) else {
                return "가림 영역의 위치나 크기가 범위를 벗어났습니다."
            }
            guard region.time > previous else { return "가림 영역의 시간 순서가 올바르지 않습니다." }
            previous = region.time
        }
        return nil
    }

    /// The region at absolute source time `t`, or nil when the mask is not present then.
    public func region(at t: Double) -> PrivacyRegion? {
        guard enabled, let first = regions.first, let last = regions.last else { return nil }
        if regions.count == 1 { return first }
        let edge = holdSeconds / 2
        if t < first.time { return first.time - t <= edge ? first : nil }
        if t >= last.time { return t - last.time <= edge ? last : nil }
        var lower = 0, upper = regions.count - 1
        while upper - lower > 1 { let middle = (lower + upper) / 2; if regions[middle].time <= t { lower = middle } else { upper = middle } }
        let a = regions[lower], b = regions[upper]
        guard b.time - a.time <= holdSeconds else {
            // A gap: the region is shown just after the earlier and just before the later sample only.
            if t - a.time <= edge { return a }
            if b.time - t <= edge { return b }
            return nil
        }
        let f = (t - a.time) / (b.time - a.time)
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * f }
        return PrivacyRegion(time: t, centerX: mix(a.centerX, b.centerX), centerY: mix(a.centerY, b.centerY), width: mix(a.width, b.width), height: mix(a.height, b.height))
    }

    /// Source-time span the mask covers (for the inspector).
    public var span: ClosedRange<Double>? {
        guard let first = regions.first, let last = regions.last else { return nil }
        return first.time...last.time
    }
}
