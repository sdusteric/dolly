import DollyCore
import SwiftUI

/// No takes yet (spec 6.5): one sentence and the Record + Import buttons.
struct EmptyStateView: View {
    static let message = "Record a window, an area or the whole screen. Dolly zooms in where you click."
    let shortcut: String
    let record: () -> Void
    let importVideo: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(Self.message)
                .font(.system(size: 15))
                .foregroundStyle(Theme.ink.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            HStack(spacing: 10) {
                Button(action: record) {
                    HStack(spacing: 6) { RecordDot(); Text("Record"); ShortcutHint(text: shortcut) }
                }
                .buttonStyle(DollyButtonStyle(kind: .primary))
                Button(action: importVideo) {
                    HStack(spacing: 6) { Text("Import Video…"); ShortcutHint(text: "⌘O") }
                }
                .buttonStyle(DollyButtonStyle())
            }
            Text("Or drop a \(TakeImporter.supportedFormatsText) video here to cut, zoom, blur and export.")
                .font(Theme.Font.meta)
                .foregroundStyle(Theme.muted.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
