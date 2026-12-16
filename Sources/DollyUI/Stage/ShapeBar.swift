import DollyCore
import SwiftUI

/// The shapes above the stage (studio spec item 1), with the export size and expand toggle beside them.
struct ShapeBar: View {
    @Bindable var editor: EditorModel
    var isExpanded: Bool = false
    var toggleExpand: () -> Void = {}
    @Environment(\.dollyShot) private var shot

    var body: some View {
        let shape = editor.take.currentShape
        let pixelSize = shape.pixelSize(recording: editor.take.size)
        HStack(spacing: 8) {
            StudioSegmented(ShapePreset.allCases, selected: shape, label: \.label, itemPadding: 12) { editor.setShape($0) }
                .fixedSize()
                .accessibilityLabel("Shape")
            Spacer(minLength: 0)
            if !shot, !editor.suggestedAutoReframe.isEmpty {
                Button("Auto-frame pointer") { editor.applyAutoReframe() }
                    .buttonStyle(DollyButtonStyle())
                    .lineLimit(1)
                    .fixedSize()
                    .help("Add follow-pointer zooms across uncovered stretches for \(shape.label)")
            }
            ViewThatFits(in: .horizontal) {
                Text(StudioInspectorModel.shapeNote(shape, recording: editor.take.size))
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted.color)
                    .lineLimit(1)
                    .fixedSize()
                Text("\(pixelSize.width) × \(pixelSize.height)")
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted.color)
                    .lineLimit(1)
                    .fixedSize()
            }
            Button(action: toggleExpand) {
                Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(SquareToggleButtonStyle(active: isExpanded))
            .accessibilityLabel(isExpanded ? "Exit expanded preview" : "Expand preview")
            .help(isExpanded ? "Show sidebar and inspector (F or Esc)" : "Expand preview (F)")
        }
    }
}

private struct SquareToggleButtonStyle: ButtonStyle {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? Theme.onPrimary.color : Theme.ink.color)
            .frame(width: Theme.Size.controlHeight, height: Theme.Size.controlHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Size.controlRadius).fill(fill(pressed: configuration.isPressed)))
            .overlay(RoundedRectangle(cornerRadius: Theme.Size.controlRadius)
                .strokeBorder(active ? Color.clear : Theme.control.color, lineWidth: 1))
            .animation(reduceMotion ? nil : .easeOut(duration: Theme.Motion.press), value: configuration.isPressed)
    }

    private func fill(pressed: Bool) -> Color {
        active ? Theme.primary.color.opacity(pressed ? 0.82 : 1) : (pressed ? Theme.active.color : Theme.sheet.color)
    }
}
