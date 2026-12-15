import DollyCore
import SwiftUI
import UniformTypeIdentifiers

/// The editor window (spec 6.1, direction A): toolbar and takes sidebar on the frame color, the
/// work on a sheet inset 8 pt from the right and bottom edges.
public struct EditorView: View {
    @Bindable var model: EditorScreenModel
    let showsWindowControls: Bool
    let workspace: (EditorModel) -> AnyView
    @State private var isDropTargeted = false

    public init(model: EditorScreenModel, showsWindowControls: Bool = false,
                workspace: @escaping (EditorModel) -> AnyView = { _ in AnyView(EmptyView()) }) {
        self.model = model
        self.showsWindowControls = showsWindowControls
        self.workspace = workspace
    }

    public var body: some View {
        VStack(spacing: 0) {
            ToolbarView(title: model.editor?.take.name, rename: { model.editor?.renameTake($0) },
                        facts: model.editor.map { TakeFacts.line($0.take) },
                        recordShortcut: model.recordShortcut, canExport: model.editor != nil,
                        showsWindowControls: showsWindowControls, importVideo: model.onImport,
                        record: model.onRecord, export: model.onExport)
            HStack(spacing: 0) {
                TakesSidebar(rows: model.rows, selected: model.editor?.take.id, footer: model.footer, renaming: $model.renaming,
                             poster: { row in row.takeID.flatMap { model.posters[$0] } },
                             select: { row in model.entry(row).map(model.onSelect) },
                             rename: { row, name in model.entry(row).map { model.onRename($0, name) } },
                             reveal: { row in model.entry(row).map(model.onReveal) },
                             trash: { row in model.entry(row).map(model.onTrash) })
                sheet
                    .padding(.trailing, Theme.Size.sheetInset)
                    .padding(.bottom, Theme.Size.sheetInset)
            }
        }
        .background(Theme.frame.color)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var sheet: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Size.sheetRadius).fill(Theme.sheet.color)
            RoundedRectangle(cornerRadius: Theme.Size.sheetRadius)
                .strokeBorder(Theme.border.color, lineWidth: 1)
            if let editor = model.editor {
                workspace(editor)
            } else {
                EmptyStateView(shortcut: model.recordShortcut, record: model.onRecord, importVideo: model.onImport)
            }
        }
        .overlay {
            if isDropTargeted {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.Size.sheetRadius)
                        .fill(Theme.sheet.color.opacity(0.72))
                    RoundedRectangle(cornerRadius: Theme.Size.sheetRadius)
                        .strokeBorder(Theme.tape.color, lineWidth: 2)
                    Label("Drop video to import", systemImage: "square.and.arrow.down")
                        .font(Theme.Font.bodyMedium)
                        .foregroundStyle(Theme.ink.color)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Theme.raised.color))
                        .overlay(Capsule().strokeBorder(Theme.border.color, lineWidth: 1))
                }
                .allowsHitTesting(false)
            } else if model.isImporting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Importing video…").font(Theme.Font.bodyMedium).foregroundStyle(Theme.ink.color)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Theme.raised.color))
                .overlay(Capsule().strokeBorder(Theme.border.color, lineWidth: 1))
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Size.sheetRadius))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let onImportURLs = model.onImportURLs
        Task {
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = await Self.loadURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                await MainActor.run { onImportURLs(urls) }
            }
        }
        return true
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }
}
