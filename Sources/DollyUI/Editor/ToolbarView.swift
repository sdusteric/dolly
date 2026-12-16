import DollyCore
import SwiftUI

nonisolated public enum TakeFacts {
    /// "Window, 848 × 858 pt, 60 fps, recorded today 10:42".
    public static func line(_ take: Take, now: Date = Date(), calendar: Calendar = .current) -> String {
        let kind = switch take.target {
        case .window: "Window"
        case .area: "Area"
        case .display: "Display"
        case .imported: "Video"
        }
        let time = take.created.formatted(.dateTime.hour().minute())
        let day: String
        if calendar.isDate(take.created, inSameDayAs: now) {
            day = "today \(time)"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(take.created, inSameDayAs: yesterday) {
            day = "yesterday \(time)"
        } else {
            day = take.created.formatted(.dateTime.month(.abbreviated).day())
        }
        let unit = take.target == .imported ? "px" : "pt"
        let verb = take.target == .imported ? "imported" : "recorded"
        return "\(kind), \(Int(take.size.width)) × \(Int(take.size.height)) \(unit), \(take.fps) fps, \(verb) \(day)"
    }
}

/// The toolbar on the frame color (spec 6.1): the take's name (editable) and facts, Record and Export.
struct ToolbarView: View {
    let title: String?
    var rename: (String) -> Void = { _ in }
    let facts: String?
    let recordShortcut: String
    let canExport: Bool
    let showsWindowControls: Bool
    var sidebarVisible: Bool = true
    let importVideo: () -> Void
    let record: () -> Void
    let export: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if showsWindowControls {
                // Shot mode draws the traffic lights the real window puts here.
                HStack(spacing: 8) {
                    ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { hex in
                        Circle().fill(Color(nsColor: ThemeRGBA(hex: UInt32(hex)).nsColor)).frame(width: 12, height: 12)
                    }
                }
                .padding(.leading, 20)
            }
            if sidebarVisible {
                Spacer().frame(width: showsWindowControls ? Theme.Size.sidebar - 80 : Theme.Size.sidebar)
            } else if !showsWindowControls {
                // Matches the 72 pt traffic-lights width of shot mode (plus HStack spacing).
                Spacer().frame(width: 72)
            }
            if let title {
                TakeTitleField(title: title, rename: rename)
            }
            if let facts {
                Text(facts).font(Theme.Font.body).monospacedDigit().foregroundStyle(Theme.muted.color).lineLimit(1)
            }
            Spacer(minLength: 16)
            Button(action: importVideo) {
                HStack(spacing: 6) { Text("Import"); ShortcutHint(text: "⌘O") }
            }
            .buttonStyle(DollyButtonStyle())
            .fixedSize()
            .help("Import a \(TakeImporter.supportedFormatsText) video file to edit")
            Button(action: record) {
                HStack(spacing: 6) { RecordDot(); Text("Record"); ShortcutHint(text: recordShortcut) }
            }
            .buttonStyle(DollyButtonStyle())
            .fixedSize()
            Button(action: export) {
                HStack(spacing: 6) { Text("Export"); ShortcutHint(text: "⌘E") }
            }
            .buttonStyle(DollyButtonStyle(kind: canExport ? .primary : .secondary))
            .fixedSize()
            .disabled(!canExport)
            .opacity(canExport ? 1 : 0.45)
        }
        .padding(.trailing, 16)
        .frame(height: Theme.Size.toolbar)
    }
}

/// The take's name, edited in place: Return or clicking away renames, Esc puts it back. The
/// export file is named after it.
private struct TakeTitleField: View {
    let title: String
    let rename: (String) -> Void
    @State private var text = ""
    @FocusState private var editing: Bool
    @Environment(\.dollyShot) private var shot

    var body: some View {
        Group {
            if shot {
                Text(title)
            } else {
                TextField("Take name", text: $text)
                    .textFieldStyle(.plain)
                    .frame(maxWidth: 300, alignment: .leading)
                    .focused($editing)
                    .onAppear { text = title }
                    .onChange(of: title) { text = title }
                    .onSubmit { commit() }
                    .onChange(of: editing) { if !editing { commit() } }
                    .onExitCommand {
                        text = title
                        editing = false
                    }
                    .help("Rename this take. Exports use its name.")
            }
        }
        .font(Theme.Font.display(15))
        .foregroundStyle(Theme.ink.color)
        .lineLimit(1)
        .accessibilityLabel("Take name")
        .accessibilityAddTraits(.isHeader)
    }

    private func commit() {
        if text != title { rename(text) }
        // A blank name is refused; an accepted one comes back through onChange(of: title).
        text = title
    }
}
