import CoreGraphics
import Foundation

/// Suggests follow-pointer zooms across uncovered gaps when reframing a wide recording into a
/// tall or square export shape (9:16, 4:5, 1:1).
public enum AutoReframer {
    public static let moveIn = 0.4
    public static let moveOut = 0.4
    public static let minimumAspectRatio = 1.15
    public static let minDepth = 1.5
    public static let maxDepth = 2.4

    public static func recommendedDepth(shape: ShapePreset, recordingSize: CGSize, padding: Double) -> Double? {
        guard shape != .original, shape != .wide16x9 else { return nil }
        guard recordingSize.width > 0, recordingSize.height > 0 else { return nil }

        let layout = ShapeLayout(shape: shape, recordingSize: recordingSize, padding: padding)
        let recordingAspect = recordingSize.width / recordingSize.height
        let canvasAspect = layout.canvas.width / max(layout.canvas.height, 1)
        let ratio = recordingAspect / max(canvasAspect, 1e-6)
        guard ratio > minimumAspectRatio else { return nil }

        let scaled = (ratio * 0.75 * 10).rounded() / 10
        return min(max(scaled, minDepth), maxDepth)
    }

    public static func suggest(for take: Take, pointer: PointerPath?, shape: ShapePreset? = nil) -> [Zoom] {
        let targetShape = shape ?? take.currentShape
        guard let pointer,
              let depth = recommendedDepth(shape: targetShape, recordingSize: take.size, padding: take.look.padding)
        else { return [] }

        let trim = take.trim
        let minLength = moveIn + moveOut + EditorModel.minGap
        let existing = take.zooms
            .filter { $0.end > trim.lowerBound + 1e-9 && $0.start < trim.upperBound - 1e-9 }
            .sorted { $0.start < $1.start }

        var gaps: [ClosedRange<Double>] = []
        var cursor = trim.lowerBound
        for zoom in existing {
            let clampedStart = min(max(zoom.start, trim.lowerBound), trim.upperBound)
            if clampedStart > cursor + 1e-9 {
                gaps.append(cursor...clampedStart)
            }
            cursor = max(cursor, min(zoom.end, trim.upperBound))
        }
        if trim.upperBound > cursor + 1e-9 {
            gaps.append(cursor...trim.upperBound)
        }

        let fallbackCenter = CGPoint(x: take.size.width / 2, y: take.size.height / 2)
        return gaps.compactMap { gap in
            guard gap.upperBound - gap.lowerBound >= minLength - 1e-9 else { return nil }
            let raw = pointer.rawPosition(at: gap.lowerBound)
                ?? pointer.position(at: gap.lowerBound)
                ?? fallbackCenter
            let aim = CGPoint(
                x: min(max(raw.x, 0), max(take.size.width, 0)),
                y: min(max(raw.y, 0), max(take.size.height, 0))
            )
            return Zoom(
                start: gap.lowerBound,
                end: gap.upperBound,
                aim: aim,
                depth: depth,
                mode: .follow,
                moveIn: moveIn,
                moveOut: moveOut,
                source: .auto,
                clickIDs: [],
                name: "Auto-frame \(targetShape.label)"
            )
        }
    }
}
