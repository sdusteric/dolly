import CoreGraphics
import Foundation
import Testing
@testable import DollyCore

@MainActor @Suite struct RedactionTests {
    private func sampleTake(duration: Double = 10) -> Take {
        Take(
            name: "redaction-test",
            target: .display,
            size: CGSize(width: 1440, height: 900),
            pixelScale: 1,
            fps: 60,
            duration: duration
        )
    }

    @Test func decodesLegacyTakeWithoutRedactionsAndRoundTripsSorted() throws {
        var take = sampleTake()
        let encoded = try JSONEncoder().encode(take)
        let decoded = try JSONDecoder().decode(Take.self, from: encoded)
        #expect(decoded.redactionRegions.isEmpty)
        #expect(decoded.redactions == nil)

        take.redactionRegions = [
            RedactionRegion(start: 5, end: 8, rect: CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)),
            RedactionRegion(start: 1, end: 3, rect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)),
        ]
        let reencoded = try JSONEncoder().encode(take)
        let redecoded = try JSONDecoder().decode(Take.self, from: reencoded)
        #expect(redecoded.redactionRegions.map(\.start) == [1, 5])
        #expect(redecoded.activeRedactions(at: 2).count == 1)
        #expect(redecoded.activeRedactions(at: 3).isEmpty)
        #expect(redecoded.activeRedactions(at: 6).count == 1)
    }

    @Test func editorAddResizeMoveUpdateRemoveAndUndo() {
        let editor = EditorModel(take: sampleTake(duration: 10), pointer: nil)
        let id = editor.addRedaction(
            from: 2,
            to: 4,
            rect: CGRect(x: -0.2, y: 0.9, width: 0.3, height: 0.3),
            blurRadius: 20
        )
        #expect(id != nil)
        guard let id, let added = editor.redaction(id) else {
            Issue.record("Expected redaction to be added")
            return
        }
        #expect(added.rect.minX == 0)
        #expect(approx(added.rect.maxY, 1.0))

        editor.resizeRedaction(id, edge: .end, to: 6)
        #expect(approx(editor.redaction(id)?.end ?? 0, 6))

        editor.moveRedaction(id, by: 2)
        #expect(approx(editor.redaction(id)?.start ?? 0, 4))
        #expect(approx(editor.redaction(id)?.end ?? 0, 8))

        editor.updateRedaction(id, rect: CGRect(x: 0.25, y: 0.25, width: 0.4, height: 0.4))
        #expect(editor.redaction(id)?.rect == CGRect(x: 0.25, y: 0.25, width: 0.4, height: 0.4))

        editor.removeRedaction(id)
        #expect(editor.take.redactionRegions.isEmpty)

        editor.undo()
        #expect(editor.take.redactionRegions.count == 1)
        editor.undo()
        #expect(approx(editor.redaction(id)?.start ?? 0, 4))
        editor.undo()
        editor.undo()
        editor.undo()
        #expect(editor.take.redactionRegions.isEmpty)
    }

    @Test func setTrimClampsAndDropsTooShortRedactions() {
        var take = sampleTake(duration: 10)
        let kept = RedactionRegion(start: 1, end: 5, rect: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))
        let dropped = RedactionRegion(start: 0, end: 2.1, rect: CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2))
        take.redactionRegions = [dropped, kept]

        let editor = EditorModel(take: take, pointer: nil)
        editor.setTrim(2.0...8.0)

        #expect(editor.take.redactionRegions.count == 1)
        #expect(editor.take.redactionRegions[0].id == kept.id)
        #expect(approx(editor.take.redactionRegions[0].start, 2.0))
        #expect(approx(editor.take.redactionRegions[0].end, 5.0))
    }

    @Test func selectionBlurStrengthNudgeAndUndoCleanup() {
        let editor = EditorModel(take: sampleTake(duration: 10), pointer: nil)
        let added = editor.addRedaction(at: 1.0)
        #expect(added != nil)
        #expect(editor.selectedRedaction == added)

        guard let id = added else { return }
        editor.setRedactionBlur(id, radius: 100)
        #expect(editor.redaction(id)?.blurRadius == EditorModel.blurRadiusRange.upperBound)

        editor.setRedactionBlur(id, radius: 1)
        #expect(editor.redaction(id)?.blurRadius == EditorModel.blurRadiusRange.lowerBound)

        editor.nudgeRedaction(id, dx: 0.1, dy: -0.05)
        #expect(approx(Double(editor.redaction(id)?.rect.minX ?? 0), 0.45))
        #expect(approx(Double(editor.redaction(id)?.rect.minY ?? 0), 0.30))

        editor.removeSelected()
        #expect(editor.take.redactionRegions.isEmpty)
        #expect(editor.selectedRedaction == nil)

        editor.undo()
        #expect(editor.take.redactionRegions.count == 1)
        editor.selectRedaction(id)
        editor.undo()
        editor.undo()
        editor.undo()
        editor.undo()
        #expect(editor.take.redactionRegions.isEmpty)
        #expect(editor.selectedRedaction == nil)
    }

    @Test func rejectsNaNAndKeepsOversizedMoveInsideTrim() throws {
        let clamped = RedactionRegion.clampedRect(CGRect(x: .nan, y: 0.5, width: .nan, height: 0.2))
        #expect(clamped.minX.isFinite && clamped.width.isFinite)
        #expect(RedactionRegion.clampedBlur(.nan) == RedactionRegion.defaultBlurRadius)

        var take = sampleTake(duration: 10)
        let big = RedactionRegion(start: 1, end: 8, rect: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))
        take.redactionRegions = [big]
        take.trim = 2.0...5.0
        let editor = EditorModel(take: take, pointer: nil)
        editor.moveRedaction(big.id, by: .nan)
        editor.resizeRedaction(big.id, edge: .end, to: .nan)
        editor.moveRedaction(big.id, by: 0.5)
        let moved = try #require(editor.redaction(big.id))
        #expect(moved.start >= 2.0 && moved.end <= 5.0)
        _ = try JSONEncoder().encode(editor.take)
    }
}
