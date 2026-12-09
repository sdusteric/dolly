import CoreGraphics
import Foundation

/// A timed blur rectangle over the recording in normalized `[0, 1]` top-left coordinates.
public struct RedactionRegion: Codable, Hashable, Identifiable, Sendable {
    public static let minimumNormalizedSize = 0.02
    public static let blurRadiusRange = 10.0...60.0
    public static let defaultBlurRadius = 24.0

    public var id: UUID
    public var start: Double
    public var end: Double
    public var rect: CGRect
    public var blurRadius: Double

    public init(id: UUID = UUID(), start: Double, end: Double, rect: CGRect, blurRadius: Double = defaultBlurRadius) {
        self.id = id
        self.start = start.isFinite ? start : 0
        self.end = end.isFinite ? end : self.start
        self.rect = Self.clampedRect(rect)
        self.blurRadius = Self.clampedBlur(blurRadius)
    }

    public var length: Double { end - start }

    public func isActive(at t: Double) -> Bool {
        start <= t && t < end
    }

    public static func clampedBlur(_ radius: Double) -> Double {
        guard radius.isFinite else { return defaultBlurRadius }
        return min(max(radius, blurRadiusRange.lowerBound), blurRadiusRange.upperBound)
    }

    public static func clampedRect(_ rect: CGRect) -> CGRect {
        let rawW = rect.width.isFinite ? rect.width : minimumNormalizedSize
        let rawH = rect.height.isFinite ? rect.height : minimumNormalizedSize
        let rawX = rect.origin.x.isFinite ? rect.origin.x : 0.0
        let rawY = rect.origin.y.isFinite ? rect.origin.y : 0.0
        let w = min(max(rawW, minimumNormalizedSize), 1.0)
        let h = min(max(rawH, minimumNormalizedSize), 1.0)
        let x = min(max(rawX, 0.0), 1.0 - w)
        let y = min(max(rawY, 0.0), 1.0 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func resizedRect(from start: CGRect, dw: Double, dh: Double) -> CGRect {
        let safeStart = clampedRect(start)
        let safeDW = dw.isFinite ? dw : 0
        let safeDH = dh.isFinite ? dh : 0
        let w = min(max(safeStart.width + safeDW, minimumNormalizedSize), 1.0 - safeStart.minX)
        let h = min(max(safeStart.height + safeDH, minimumNormalizedSize), 1.0 - safeStart.minY)
        return CGRect(x: safeStart.minX, y: safeStart.minY, width: w, height: h)
    }
}

extension Take {
    public var redactionRegions: [RedactionRegion] {
        get { redactions ?? [] }
        set { redactions = newValue.isEmpty ? nil : newValue.sorted { $0.start < $1.start } }
    }

    public func activeRedactions(at t: Double) -> [RedactionRegion] {
        redactionRegions.filter { $0.isActive(at: t) }
    }
}
