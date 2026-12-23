import SwiftUI

/// Dolly's two button looks: a bordered secondary and the one near-black primary (spec 6.1). Press
/// feedback is a 120 ms background change, the family's token; Reduce Motion makes it instant.
struct DollyButtonStyle: ButtonStyle {
    enum Kind { case secondary, primary }
    var kind: Kind = .secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        DollyButtonBody(
            configuration: configuration, kind: kind,
            isEnabled: isEnabled, reduceMotion: reduceMotion
        )
    }
}

private struct DollyButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let kind: DollyButtonStyle.Kind
    let isEnabled: Bool
    let reduceMotion: Bool
    @State private var hovered = false

    var body: some View {
        configuration.label
            .font(Theme.Font.bodyMedium)
            .foregroundStyle(kind == .primary ? Theme.onPrimary.color : Theme.ink.color)
            .padding(.horizontal, 12)
            .frame(height: Theme.Size.controlHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Size.controlRadius).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: Theme.Size.controlRadius)
                .strokeBorder(kind == .primary ? Color.clear : Theme.control.color, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: Theme.Motion.press), value: configuration.isPressed)
    }

    private var fill: Color {
        switch kind {
        case .primary: Theme.primary.color.opacity(configuration.isPressed ? 0.82 : (hovered && isEnabled ? 0.92 : 1))
        case .secondary: configuration.isPressed ? Theme.active.color : (hovered && isEnabled ? Theme.raised.color : Theme.sheet.color)
        }
    }
}

/// A shortcut hint inside a button, quieter than the label.
struct ShortcutHint: View {
    let text: String
    var body: some View { Text(text).font(Theme.Font.meta).opacity(0.7) }
}

/// The record dot shared by the toolbar, the empty state and the Record bar.
struct RecordDot: View {
    var body: some View { Circle().fill(Theme.record.color).frame(width: 8, height: 8) }
}

/// Square icon buttons on the raised tone (play): the active tone while pressed, 120 ms.
struct IconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Size.controlRadius)
                .fill(configuration.isPressed ? Theme.active.color : Theme.raised.color))
            .opacity(isEnabled ? 1 : 0.45)
            .animation(reduceMotion ? nil : .easeOut(duration: Theme.Motion.press), value: configuration.isPressed)
    }
}
