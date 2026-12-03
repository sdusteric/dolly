import CoreGraphics
import Foundation
import Testing
@testable import DollyCore
@testable import DollyUI

@MainActor @Suite struct RedactionUITests {
    @Test func overlayMathMapsNormalizedAndStageCoordinates() {
        let recordingRect = CGRect(x: 100, y: 50, width: 1000, height: 500)
        let stageScale = 0.5
        let normalized = CGRect(x: 0.2, y: 0.4, width: 0.3, height: 0.2)

        let stage = RedactionOverlayMath.stageRect(for: normalized, recordingRect: recordingRect, stageScale: stageScale)
        #expect(abs(stage.minX - 150) < 0.001)
        #expect(abs(stage.minY - 125) < 0.001)
        #expect(abs(stage.width - 150) < 0.001)
        #expect(abs(stage.height - 50) < 0.001)

        // Move right by 50 stage pt (= 100 recording px = 0.1 normalized width).
        let moved = RedactionOverlayMath.normalizedRect(
            movedBy: CGSize(width: 50, height: -25),
            from: normalized,
            recordingRect: recordingRect,
            stageScale: stageScale
        )
        #expect(abs(moved.minX - 0.3) < 0.001)
        #expect(abs(moved.minY - 0.3) < 0.001)
        #expect(abs(moved.width - 0.3) < 0.001)

        // Clamp when dragged far past bounds.
        let clamped = RedactionOverlayMath.normalizedRect(
            movedBy: CGSize(width: 5000, height: 5000),
            from: normalized,
            recordingRect: recordingRect,
            stageScale: stageScale
        )
        #expect(abs(clamped.maxX - 1.0) < 0.001)
        #expect(abs(clamped.maxY - 1.0) < 0.001)

        // Shrink smaller than minimumSize clamps to redactionMinSize.
        let shrunk = RedactionOverlayMath.normalizedRect(
            resizedBy: CGSize(width: -500, height: -500),
            from: normalized,
            recordingRect: recordingRect,
            stageScale: stageScale
        )
        #expect(abs(shrunk.width - EditorModel.redactionMinSize) < 0.001)
        #expect(abs(shrunk.height - EditorModel.redactionMinSize) < 0.001)

        // With 2x zoom centered at canvas (600, 300), projected recording doubles and shifts.
        let canvasWidth = 1200.0
        let viewRect = CGRect(x: 300, y: 150, width: 600, height: 300)
        let projected = RedactionOverlayMath.projectedRecordingRect(
            recordingRect: recordingRect,
            viewRect: viewRect,
            canvasWidth: canvasWidth
        )
        #expect(abs(projected.minX - (-400)) < 0.001)
        #expect(abs(projected.width - 2000) < 0.001)
    }

    @Test func bKeyAddsSelectedRedactionAtPlayhead() {
        #expect(TimelineInput.action(key: "b", shift: false, command: false) == .addRedaction)
        #expect(TimelineInput.action(key: "B", shift: true, command: false) == .addRedaction)
        #expect(TimelineInput.action(key: "b", shift: false, command: true) == nil)

        let editor = EditorModel(take: SyntheticTake.shelfDemo(), pointer: nil)
        editor.playhead = 4.0
        TimelineInput.apply(.addRedaction, to: editor, playback: nil)

        #expect(editor.take.redactionRegions.count == 1)
        #expect(editor.selectedRedaction == editor.take.redactionRegions[0].id)
        #expect(abs(editor.take.redactionRegions[0].start - 4.0) < 0.001)
    }

    @Test func selectingRedactionPreservesCurrentInspectorTab() {
        let id = RedactionRegion.ID()
        #expect(StudioInspectorModel.tab(for: .redaction(id), previous: .look) == .look)
        #expect(StudioInspectorModel.tab(for: .redaction(id), previous: .zooms) == .zooms)
    }
}
