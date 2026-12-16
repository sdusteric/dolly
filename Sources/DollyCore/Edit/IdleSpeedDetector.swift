import Foundation

/// Finds idle stretches in a take (no zooms, captions, clicks, pointer motion or existing speed
/// regions) that can be sped up automatically.
public enum IdleSpeedDetector {
    public static let minimumIdle = 2.0
    public static let margin = 0.4
    public static let defaultSpeed: SpeedRegion.Speed = .fast(4)

    public static func suggest(
        for take: Take,
        pointer: PointerPath?,
        minimumIdle: Double = minimumIdle,
        margin: Double = margin,
        speed: SpeedRegion.Speed = defaultSpeed
    ) -> [SpeedRegion] {
        // Imported videos have no pointer log, so treating uncovered stretches as idle would
        // speed up and mute the entire video.
        guard take.target != .imported else { return [] }
        let trim = take.trim
        let minLength = max(minimumIdle, EditorModel.speedMinimum)
        guard trim.upperBound - trim.lowerBound >= minLength else { return [] }

        var rawBusy: [ClosedRange<Double>] = []
        func appendBusy(_ start: Double, _ end: Double) {
            let lo = max(start, trim.lowerBound)
            let hi = min(end, trim.upperBound)
            if hi > lo + 1e-9 { rawBusy.append(lo...hi) }
        }

        for zoom in take.zooms {
            appendBusy(zoom.start - margin, zoom.end + margin)
        }
        for caption in take.captions?.items ?? [] {
            appendBusy(caption.start - margin, caption.end + margin)
        }
        for region in take.speedRegions {
            appendBusy(region.start, region.end)
        }
        if let pointer {
            for click in pointer.clicks {
                appendBusy(click.t - margin, click.t + margin)
            }
            for interval in pointer.motionIntervals() {
                appendBusy(interval.lowerBound - margin, interval.upperBound + margin)
            }
        }

        let gaps = rawBusy.uncoveredGaps(within: trim, minimumLength: minLength)

        let proposed = gaps.map { SpeedRegion(start: $0.lowerBound, end: $0.upperBound, speed: speed) }
        guard !proposed.isEmpty else { return [] }
        let combined = (take.speedRegions + proposed).sorted { $0.start < $1.start }
        let cutRanges = combined
            .filter { $0.speed == .cut }
            .compactMap { region -> ClosedRange<Double>? in
                let lo = max(region.start, trim.lowerBound)
                let hi = min(region.end, trim.upperBound)
                return hi > lo + 1e-9 ? lo...hi : nil
            }
            .mergedRanges()
        let cutDuration = cutRanges.reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) }
        guard (trim.upperBound - trim.lowerBound) - cutDuration >= EditorModel.clipMinimum - 1e-9 else {
            return []
        }
        let map = TimeMap(trim: trim, regions: combined)
        guard map.duration >= EditorModel.clipMinimum, map.pieces.count > 0 else { return [] }
        return proposed
    }
}

extension Array where Element == ClosedRange<Double> {
    func mergedRanges(tolerance: Double = 1e-9) -> [ClosedRange<Double>] {
        let sorted = self.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound + tolerance {
                merged[merged.count - 1] = last.lowerBound...Swift.max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    func uncoveredGaps(within bounds: ClosedRange<Double>, minimumLength: Double) -> [ClosedRange<Double>] {
        let clamped = compactMap { range -> ClosedRange<Double>? in
            let lo = Swift.max(range.lowerBound, bounds.lowerBound)
            let hi = Swift.min(range.upperBound, bounds.upperBound)
            return hi > lo + 1e-9 ? lo...hi : nil
        }.mergedRanges()
        var gaps: [ClosedRange<Double>] = []
        var cursor = bounds.lowerBound
        for busy in clamped {
            if busy.lowerBound - cursor >= minimumLength - 1e-9 {
                gaps.append(cursor...busy.lowerBound)
            }
            cursor = Swift.max(cursor, busy.upperBound)
        }
        if bounds.upperBound - cursor >= minimumLength - 1e-9 {
            gaps.append(cursor...bounds.upperBound)
        }
        return gaps
    }
}
