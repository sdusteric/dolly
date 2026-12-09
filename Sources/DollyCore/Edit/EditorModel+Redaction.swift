import CoreGraphics
import Foundation

/// Timed privacy blur boxes over the recording, kept sorted and inside `take.trim`.
extension EditorModel {
    public static let redactionMinimum = 0.2
    public static let defaultRedactionLength = 2.0
    public static let redactionMinSize = RedactionRegion.minimumNormalizedSize
    public static let blurRadiusRange = RedactionRegion.blurRadiusRange
    public static let defaultRedactionRect = CGRect(x: 0.35, y: 0.35, width: 0.30, height: 0.20)

    public func redaction(_ id: RedactionRegion.ID) -> RedactionRegion? {
        take.redactionRegions.first { $0.id == id }
    }

    public var selectedRedaction: RedactionRegion.ID? {
        if case .redaction(let id) = selection { id } else { nil }
    }

    public func selectRedaction(_ id: RedactionRegion.ID?) {
        selection = id.map(Selection.redaction)
    }

    @discardableResult
    public func addRedaction(
        at t: Double,
        rect: CGRect = defaultRedactionRect,
        blurRadius: Double = RedactionRegion.defaultBlurRadius
    ) -> RedactionRegion.ID? {
        addRedaction(from: t, to: t + Self.defaultRedactionLength, rect: rect, blurRadius: blurRadius)
    }

    @discardableResult
    public func addRedaction(
        from t0: Double,
        to t1: Double,
        rect: CGRect,
        blurRadius: Double = RedactionRegion.defaultBlurRadius
    ) -> RedactionRegion.ID? {
        guard t0.isFinite, t1.isFinite else { return nil }
        let trim = take.trim
        let start = max(min(t0, t1), trim.lowerBound)
        let end = min(max(t0, t1), trim.upperBound)
        guard end - start >= Self.redactionMinimum - 1e-9 else { return nil }
        let region = RedactionRegion(start: start, end: end, rect: rect, blurRadius: blurRadius)
        change { $0.redactionRegions.append(region) }
        selection = .redaction(region.id)
        return region.id
    }

    public func updateRedaction(_ id: RedactionRegion.ID, rect: CGRect) {
        editRedaction(id) { region, _ in region.rect = RedactionRegion.clampedRect(rect) }
    }

    public func setRedactionBlur(_ id: RedactionRegion.ID, radius: Double) {
        guard radius.isFinite else { return }
        editRedaction(id) { region, _ in region.blurRadius = RedactionRegion.clampedBlur(radius) }
    }

    public func nudgeRedaction(_ id: RedactionRegion.ID, dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite else { return }
        editRedaction(id) { region, _ in region.rect = RedactionRegion.clampedRect(region.rect.offsetBy(dx: dx, dy: dy)) }
    }

    public func resizeRedaction(_ id: RedactionRegion.ID, edge: Edge, to t: Double) {
        guard t.isFinite else { return }
        editRedaction(id) { region, trim in
            switch edge {
            case .start:
                region.start = min(max(t, trim.lowerBound), region.end - Self.redactionMinimum)
            case .end:
                region.end = max(min(t, trim.upperBound), region.start + Self.redactionMinimum)
            }
        }
    }

    public func moveRedaction(_ id: RedactionRegion.ID, by dt: Double) {
        guard dt.isFinite else { return }
        editRedaction(id) { region, trim in
            let trimLength = max(trim.upperBound - trim.lowerBound, 0)
            let length = min(max(region.length, Self.redactionMinimum), trimLength)
            let maxStart = max(trim.lowerBound, trim.upperBound - length)
            let start = min(max(region.start + dt, trim.lowerBound), maxStart)
            region.start = start
            region.end = min(trim.upperBound, start + length)
        }
    }

    public func removeRedaction(_ id: RedactionRegion.ID) {
        guard redaction(id) != nil else { return }
        change { $0.redactionRegions.removeAll { $0.id == id } }
        if selection == .redaction(id) { selection = nil }
    }

    private func editRedaction(_ id: RedactionRegion.ID, _ body: (inout RedactionRegion, ClosedRange<Double>) -> Void) {
        guard redaction(id) != nil else { return }
        let trim = take.trim
        change { take in
            var regions = take.redactionRegions
            guard let i = regions.firstIndex(where: { $0.id == id }) else { return }
            body(&regions[i], trim)
            take.redactionRegions = regions
        }
    }
}
