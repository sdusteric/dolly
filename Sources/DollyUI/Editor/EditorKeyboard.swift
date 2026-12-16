import AppKit
import DollyCore
import SwiftUI

/// Window-level keyboard routing for the editor: Delete / Forward Delete removes any selected
/// timeline or stage item (blur, zoom, cut/speed, caption), Escape clears selection or exits
/// expanded preview, arrows nudge active stage overlays when paused, and playback/edit shortcuts
/// work without requiring focus on one specific subview.
@MainActor
public enum EditorKeyboard {
    public static let deleteKeyCode: UInt16 = 51
    public static let forwardDeleteKeyCode: UInt16 = 117
    public static let escapeKeyCode: UInt16 = 53
    public static let spaceKeyCode: UInt16 = 49
    public static let tabKeyCode: UInt16 = 48
    public static let leftArrowKeyCode: UInt16 = 123
    public static let rightArrowKeyCode: UInt16 = 124
    public static let downArrowKeyCode: UInt16 = 125
    public static let upArrowKeyCode: UInt16 = 126

    @discardableResult
    public static func handle(
        keyCode: UInt16,
        characters: String,
        typedCharacters: String = "",
        modifiers: NSEvent.ModifierFlags,
        isRepeat: Bool = false,
        editor: EditorModel,
        playback: (any PlaybackControlling)?,
        isPlaying: Bool,
        isStageExpanded: Bool = false,
        onToggleExpand: () -> Void = {}
    ) -> Bool {
        let command = modifiers.contains(.command)
        let control = modifiers.contains(.control)
        let option = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)
        guard !command && !control else { return false }

        // Allow Option only when a non-US layout produces "[" or "]" (e.g., German/French/Nordic).
        let effectiveTyped = typedCharacters.isEmpty ? characters : typedCharacters
        if option {
            guard !isRepeat, effectiveTyped == "[" || effectiveTyped == "]" else { return false }
            let action: TimelineAction = effectiveTyped == "[" ? .trimStart : .trimEnd
            TimelineInput.apply(action, to: editor, playback: playback)
            return true
        }

        if keyCode == deleteKeyCode || keyCode == forwardDeleteKeyCode {
            guard editor.canRemoveSelected else { return false }
            if !isRepeat { editor.removeSelected() }
            return true
        }

        if keyCode == escapeKeyCode {
            if editor.selection != nil {
                if !isRepeat { editor.select(nil) }
                return true
            }
            if isStageExpanded {
                if !isRepeat { onToggleExpand() }
                return true
            }
            return false
        }

        if !shift && characters.lowercased() == "f" {
            if !isRepeat { onToggleExpand() }
            return true
        }

        if !isPlaying, handleStageOverlay(keyCode: keyCode, characters: characters, shift: shift, editor: editor) {
            return true
        }

        guard let key = keyEquivalent(keyCode: keyCode, characters: characters, shift: shift),
              let action = TimelineInput.action(key: key, shift: shift, command: false) else {
            return false
        }
        // Only arrow stepping repeats while held; discrete toggles/creations fire once per keydown.
        if isRepeat {
            switch action {
            case .step, .stepBack: break
            default: return true
            }
        }
        TimelineInput.apply(action, to: editor, playback: playback)
        return true
    }

    private static func handleStageOverlay(keyCode: UInt16, characters: String, shift: Bool, editor: EditorModel) -> Bool {
        if let id = editor.selectedRedaction,
           let region = editor.redaction(id),
           region.isActive(at: editor.playhead) {
            let delta = shift ? 0.05 : 0.01
            switch keyCode {
            case leftArrowKeyCode: editor.nudgeRedaction(id, dx: -delta, dy: 0); return true
            case rightArrowKeyCode: editor.nudgeRedaction(id, dx: delta, dy: 0); return true
            case upArrowKeyCode: editor.nudgeRedaction(id, dx: 0, dy: -delta); return true
            case downArrowKeyCode: editor.nudgeRedaction(id, dx: 0, dy: delta); return true
            default: return false
            }
        }
        if let id = editor.selectedZoom, let zoom = editor.zoom(id) {
            let step: Double = shift ? 10 : 1
            switch keyCode {
            case leftArrowKeyCode: editor.nudgeAim(id, dx: -step, dy: 0); return true
            case rightArrowKeyCode: editor.nudgeAim(id, dx: step, dy: 0); return true
            case upArrowKeyCode: editor.nudgeAim(id, dx: 0, dy: -step); return true
            case downArrowKeyCode: editor.nudgeAim(id, dx: 0, dy: step); return true
            default:
                if characters == "-" { editor.setDepth(id, zoom.depth - 0.1); return true }
                if characters == "=" || characters == "+" { editor.setDepth(id, zoom.depth + 0.1); return true }
                return false
            }
        }
        return false
    }

    private static func keyEquivalent(keyCode: UInt16, characters: String, shift: Bool) -> KeyEquivalent? {
        switch keyCode {
        case spaceKeyCode: return .space
        case tabKeyCode: return .tab
        case leftArrowKeyCode: return .leftArrow
        case rightArrowKeyCode: return .rightArrow
        default:
            guard characters.count == 1 else { return nil }
            let resolved = shift ? characters : characters.lowercased()
            return resolved.first.map { KeyEquivalent($0) }
        }
    }
}
