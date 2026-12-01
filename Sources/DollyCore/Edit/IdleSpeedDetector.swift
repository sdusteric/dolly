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

        let merged = merge(rawBusy)
        var gaps: [ClosedRange<Double>] = []
        var cursor = trim.lowerBound
        for busy in merged {
            if busy.lowerBound - cursor >= minLength - 1e-9 {
                gaps.append(cursor...busy.lowerBound)
            }
            cursor = max(cursor, busy.upperBound)
        }
        if trim.upperBound - cursor >= minLength - 1e-9 {
            gaps.append(cursor...trim.upperBound)
        }

        let proposed = gaps.map { SpeedRegion(start: $0.lowerBound, end: $0.upperBound, speed: speed) }
        guard !proposed.isEmpty else { return [] }
        let combined = (take.speedRegions + proposed).sorted { $0.start < $1.start }
        let map = TimeMap(trim: trim, regions: combined)
        guard map.duration >= EditorModel.clipMinimum, map.pieces.count > 0 else { return [] }
        return proposed
    }

    private static func merge(_ ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound + 1e-9 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
