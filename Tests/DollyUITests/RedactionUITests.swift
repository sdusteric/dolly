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

    @Test func editorKeyboardDeleteRemovesBlurZoomCutAndCaption() {
        let editor = EditorModel(take: SyntheticTake.shelfDemo(), pointer: nil)
        editor.playhead = 4.0

        // Blur (redaction) deleted by Backspace.
        editor.addRedaction(at: 4.0)
        #expect(editor.take.redactionRegions.count == 1)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                      editor: editor, playback: nil, isPlaying: false))
        #expect(editor.take.redactionRegions.isEmpty && editor.selection == nil)

        // Blur deleted by Forward Delete even while playing.
        editor.addRedaction(at: 4.0)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.forwardDeleteKeyCode, characters: "", modifiers: [],
                                      editor: editor, playback: nil, isPlaying: true))
        #expect(editor.take.redactionRegions.isEmpty)

        // Cut deleted by Backspace.
        editor.addCut(at: 4.0)
        #expect(editor.take.speedRegions.count == 1)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                      editor: editor, playback: nil, isPlaying: false))
        #expect(editor.take.speedRegions.isEmpty)

        // Zoom deleted by Backspace.
        editor.addZoom(at: 4.0)
        #expect(editor.take.zooms.count == 1)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                      editor: editor, playback: nil, isPlaying: false))
        #expect(editor.take.zooms.isEmpty)

        // Caption deleted by Backspace.
        editor.addCaption(at: 4.0)
        #expect(editor.take.captions?.items.count == 1)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                      editor: editor, playback: nil, isPlaying: false))
        #expect(editor.take.captions?.items.isEmpty == true)

        // Delete with nothing selected or camera selected returns false; Command+Delete is ignored.
        #expect(!EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                       editor: editor, playback: nil, isPlaying: false))
        editor.selection = .camera
        #expect(!EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: [],
                                       editor: editor, playback: nil, isPlaying: false))
        editor.addRedaction(at: 4.0)
        #expect(!EditorKeyboard.handle(keyCode: EditorKeyboard.deleteKeyCode, characters: "\u{7F}", modifiers: .command,
                                       editor: editor, playback: nil, isPlaying: false))
        #expect(editor.take.redactionRegions.count == 1)
    }

    @Test func editorKeyboardEscapeNudgeAndPlayheadKeys() {
        final class FakePlayback: PlaybackControlling {
            var toggles = 0
            func togglePlay() { toggles += 1 }
            func shuttle(_ rate: Double) {}
        }
        let playback = FakePlayback()
        let editor = EditorModel(take: SyntheticTake.shelfDemo(), pointer: nil)
        editor.playhead = 5.0
        editor.addRedaction(at: 5.0)
        let beforeX = editor.take.redactionRegions[0].rect.minX

        // Arrow nudges active blur box while paused.
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.rightArrowKeyCode, characters: "", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false))
        #expect(editor.take.redactionRegions[0].rect.minX > beforeX)

        // Escape clears selection.
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.escapeKeyCode, characters: "\u{1B}", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false))
        #expect(editor.selection == nil)

        // Space toggles playback.
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.spaceKeyCode, characters: " ", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false))
        #expect(playback.toggles == 1)

        // F toggles expanded preview; Esc clears selection first, then exits expanded preview.
        var expanded = false
        #expect(EditorKeyboard.handle(keyCode: 3, characters: "f", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false,
                                      isStageExpanded: expanded, onToggleExpand: { expanded.toggle() }))
        #expect(expanded)
        // Key auto-repeat on F and Shift+F do not flicker or toggle.
        #expect(EditorKeyboard.handle(keyCode: 3, characters: "f", modifiers: [], isRepeat: true,
                                      editor: editor, playback: playback, isPlaying: false,
                                      isStageExpanded: expanded, onToggleExpand: { expanded.toggle() }))
        #expect(expanded)
        #expect(!EditorKeyboard.handle(keyCode: 3, characters: "F", modifiers: .shift,
                                       editor: editor, playback: playback, isPlaying: false,
                                       isStageExpanded: expanded, onToggleExpand: { expanded.toggle() }))
        #expect(expanded)

        editor.addRedaction(at: 5.0)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.escapeKeyCode, characters: "\u{1B}", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false,
                                      isStageExpanded: expanded, onToggleExpand: { expanded.toggle() }))
        #expect(editor.selection == nil && expanded)
        #expect(EditorKeyboard.handle(keyCode: EditorKeyboard.escapeKeyCode, characters: "\u{1B}", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false,
                                      isStageExpanded: expanded, onToggleExpand: { expanded.toggle() }))
        #expect(!expanded)

        // Non-US Option+[ trims start; Command+Delete is rejected by TimelineInput.action too.
        editor.playhead = 4.0
        #expect(EditorKeyboard.handle(keyCode: 23, characters: "5", typedCharacters: "[", modifiers: .option,
                                      editor: editor, playback: playback, isPlaying: false))
        #expect(editor.take.trim.lowerBound == 4.0)
        #expect(TimelineInput.action(key: .delete, shift: false, command: true) == nil)
        #expect(TimelineInput.action(key: .space, shift: false, command: true) == nil)

        // Zoom aim nudge and +/- depth keys work when paused.
        editor.addZoom(at: 6.0)
        let startDepth = editor.take.zooms[0].depth
        #expect(EditorKeyboard.handle(keyCode: 24, characters: "=", modifiers: [],
                                      editor: editor, playback: playback, isPlaying: false))
        #expect(editor.take.zooms[0].depth > startDepth)
    }
}
