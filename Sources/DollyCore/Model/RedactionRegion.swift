import CoreGraphics
import Foundation

/// A timed blur rectangle over the recording in normalized `[0, 1]` top-left coordinates.
public struct RedactionRegion: Codable, Hashable, Identifiable, Sendable {
    public static let minimumNormalizedSize = 0.02
    public static let blurRadiusRange = 10.0...60.0

    public var id: UUID
    public var start: Double
    public var end: Double
    public var rect: CGRect
    public var blurRadius: Double

    public init(id: UUID = UUID(), start: Double, end: Double, rect: CGRect, blurRadius: Double = 24) {
        self.id = id
        self.start = start
        self.end = end
        self.rect = Self.clampedRect(rect)
        self.blurRadius = Self.clampedBlur(blurRadius)
    }

    public var length: Double { end - start }

    public func isActive(at t: Double) -> Bool {
        start <= t && t < end
    }

    public static func clampedBlur(_ radius: Double) -> Double {
        min(max(radius, blurRadiusRange.lowerBound), blurRadiusRange.upperBound)
    }

    public static func clampedRect(_ rect: CGRect) -> CGRect {
        let w = min(max(rect.width, minimumNormalizedSize), 1.0)
        let h = min(max(rect.height, minimumNormalizedSize), 1.0)
        let x = min(max(rect.origin.x, 0.0), 1.0 - w)
        let y = min(max(rect.origin.y, 0.0), 1.0 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func resizedRect(from start: CGRect, dw: Double, dh: Double) -> CGRect {
        let w = min(max(start.width + dw, minimumNormalizedSize), 1.0 - start.minX)
        let h = min(max(start.height + dh, minimumNormalizedSize), 1.0 - start.minY)
        return CGRect(x: start.minX, y: start.minY, width: w, height: h)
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
