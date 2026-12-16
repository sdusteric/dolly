import AVFoundation
import DollyCore
import SwiftUI

/// The stage (spec 6.2). Play mode shows the output (the player, or a still); Aim mode, when a zoom
/// is selected and nothing plays, shows the whole recording at 1x with the zoom's corners.
public struct StageView: View {
    @Bindable var editor: EditorModel
    let image: CGImage?
    let player: AVPlayer?
    let isPlaying: Bool
    let clicks: [Click]
    let aimed: () -> Void
    let resized: (CGSize) -> Void
    let onTogglePlay: () -> Void
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    @State private var showsAimHint: Bool

    public init(editor: EditorModel, image: CGImage?, player: AVPlayer?, isPlaying: Bool, clicks: [Click],
                showsAimHint: Bool = true, aimed: @escaping () -> Void = {}, resized: @escaping (CGSize) -> Void = { _ in },
                onTogglePlay: @escaping () -> Void = {}, isExpanded: Bool = false, onToggleExpand: @escaping () -> Void = {}) {
        self.editor = editor
        self.image = image
        self.player = player
        self.isPlaying = isPlaying
        self.clicks = clicks
        self.aimed = aimed
        self.resized = resized
        self.onTogglePlay = onTogglePlay
        self.isExpanded = isExpanded
        self.onToggleExpand = onToggleExpand
        _showsAimHint = State(initialValue: showsAimHint)
    }

    private var aimZoom: Zoom? { isPlaying ? nil : editor.selectedZoom.flatMap { editor.zoom($0) } }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShapeBar(editor: editor, isExpanded: isExpanded, toggleExpand: onToggleExpand)
            GeometryReader { proxy in
                let size = fit(proxy.size)
                ZStack {
                    // A click on the stage around the output clears the selection.
                    RoundedRectangle(cornerRadius: 8).fill(Theme.raised.color)
                        .onTapGesture { editor.select(nil) }
                    ZStack(alignment: .topLeading) {
                        content
                            .frame(width: size.width, height: size.height)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if aimZoom == nil { onTogglePlay() }
                            }
                        if let zoom = aimZoom {
                            AimOverlay(model: AimOverlayModel(take: editor.take, clicks: clicks, stageSize: size), zoom: zoom, editor: editor) {
                                if showsAimHint {
                                    withAnimation(.easeOut(duration: Theme.Motion.saved)) { showsAimHint = false }
                                    aimed()
                                }
                            }
                            if showsAimHint {
                                Text(AimOverlayModel.hint)
                                    .font(Theme.Font.meta)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.55)))
                                    .offset(x: 12, y: size.height - 32)
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        } else if !isPlaying {
                            CutOutOverlay(editor: editor, stageSize: size)
                            CameraDragOverlay(editor: editor, stageSize: size)
                            RedactionOverlay(editor: editor, stageSize: size)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .coordinateSpace(.named("stage"))
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: size, initial: true) { _, size in resized(size) }
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(phases: .down) { key in handle(key) }
            }
        }
    }

    /// Keeps `PlayerLayerView` mounted underneath so entering/leaving Aim mode or toggling play
    /// never destroys and recreates `AVPlayerLayer` (eliminating black/gray flashes).
    @ViewBuilder private var content: some View {
        ZStack {
            Rectangle().fill(Theme.raised.color)
            if let player {
                PlayerLayerView(player: player)
            }
            if let image, player == nil || aimZoom != nil {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
            }
        }
    }

    /// The output frame at the take's shape, as large as the stage allows.
    private func fit(_ space: CGSize) -> CGSize {
        let canvas = editor.take.currentShape.pixelSize(recording: editor.take.size)
        let aspect = Double(canvas.width) / Double(max(canvas.height, 1))
        let width = min(space.width, space.height * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    /// Arrows nudge the aim 1 pt (Shift 10), or nudge a selected redaction box; minus and equals change zoom depth.
    private func handle(_ key: KeyPress) -> KeyPress.Result {
        guard !key.modifiers.contains(.command), !key.modifiers.contains(.control), !key.modifiers.contains(.option) else {
            return .ignored
        }
        if key.key == .escape, editor.selection != nil {
            editor.select(nil)
            return .handled
        }
        if (key.key == .delete || key.key == .deleteForward), editor.canRemoveSelected {
            editor.removeSelected()
            return .handled
        }
        if let id = editor.selectedRedaction {
            guard !isPlaying, let region = editor.redaction(id), region.isActive(at: editor.playhead) else {
                return .ignored
            }
            let delta = key.modifiers.contains(.shift) ? 0.05 : 0.01
            switch key.key {
            case .leftArrow: editor.nudgeRedaction(id, dx: -delta, dy: 0)
            case .rightArrow: editor.nudgeRedaction(id, dx: delta, dy: 0)
            case .upArrow: editor.nudgeRedaction(id, dx: 0, dy: -delta)
            case .downArrow: editor.nudgeRedaction(id, dx: 0, dy: delta)
            default: return .ignored
            }
            return .handled
        }
        guard let zoom = aimZoom else { return .ignored }
        let step: Double = key.modifiers.contains(.shift) ? 10 : 1
        switch key.key {
        case .leftArrow: editor.nudgeAim(zoom.id, dx: -step, dy: 0)
        case .rightArrow: editor.nudgeAim(zoom.id, dx: step, dy: 0)
        case .upArrow: editor.nudgeAim(zoom.id, dx: 0, dy: -step)
        case .downArrow: editor.nudgeAim(zoom.id, dx: 0, dy: step)
        case KeyEquivalent("-"): editor.setDepth(zoom.id, zoom.depth - 0.1)
        case KeyEquivalent("="): editor.setDepth(zoom.id, zoom.depth + 0.1)
        default: return .ignored
        }
        return .handled
    }
}

/// Shown only while paused when the playhead sits inside a Cut region, so the user sees immediately
/// why that stretch will be skipped on playback and export.
private struct CutOutOverlay: View {
    let editor: EditorModel
    let stageSize: CGSize

    var body: some View {
        if editor.take.timeMap.isCut(editor.playhead) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.black.opacity(0.28))
                Label("Cut out", systemImage: "scissors")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.76)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
                    .padding(12)
            }
            .frame(width: stageSize.width, height: stageSize.height)
            .allowsHitTesting(false)
        }
    }
}
