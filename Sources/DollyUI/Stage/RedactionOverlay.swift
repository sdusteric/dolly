import CoreGraphics
import DollyCore
import SwiftUI

/// Coordinate math mapping normalized recording coordinates to stage points and back.
nonisolated public enum RedactionOverlayMath {
    /// Applies the active zoom camera's crop and scale to `recordingRect` in canvas pixels.
    public static func projectedRecordingRect(recordingRect: CGRect, viewRect: CGRect, canvasWidth: Double) -> CGRect {
        guard viewRect.width > 0 else { return recordingRect }
        let zoom = canvasWidth / viewRect.width
        return CGRect(
            x: (recordingRect.minX - viewRect.minX) * zoom,
            y: (recordingRect.minY - viewRect.minY) * zoom,
            width: recordingRect.width * zoom,
            height: recordingRect.height * zoom
        )
    }

    public static func stageRect(for normalized: CGRect, recordingRect: CGRect, stageScale: Double) -> CGRect {
        let rx = recordingRect.minX + normalized.minX * recordingRect.width
        let ry = recordingRect.minY + normalized.minY * recordingRect.height
        let rw = normalized.width * recordingRect.width
        let rh = normalized.height * recordingRect.height
        return CGRect(x: rx * stageScale, y: ry * stageScale, width: rw * stageScale, height: rh * stageScale)
    }

    public static func normalizedRect(movedBy delta: CGSize, from start: CGRect,
                                      recordingRect: CGRect, stageScale: Double) -> CGRect {
        let w = recordingRect.width * stageScale
        let h = recordingRect.height * stageScale
        guard w > 0, h > 0 else { return start }
        return RedactionRegion.clampedRect(start.offsetBy(dx: delta.width / w, dy: delta.height / h))
    }

    public static func normalizedRect(resizedBy delta: CGSize, from start: CGRect,
                                      recordingRect: CGRect, stageScale: Double) -> CGRect {
        let w = recordingRect.width * stageScale
        let h = recordingRect.height * stageScale
        guard w > 0, h > 0 else { return start }
        return RedactionRegion.resizedRect(from: start, dw: delta.width / w, dh: delta.height / h)
    }
}

struct RedactionOverlay: View {
    @Bindable var editor: EditorModel
    let stageSize: CGSize
    @State private var dragStart: (id: RedactionRegion.ID, rect: CGRect)?

    private func activeViewRect(for take: Take, layout: ShapeLayout) -> CGRect {
        guard !take.zooms.isEmpty else { return CGRect(origin: .zero, size: layout.canvas) }
        let cameraPath = CameraPath(
            zooms: take.zooms,
            layout: layout,
            pointer: editor.pointer.map { p in { @Sendable t in p.position(at: t) } },
            duration: take.duration
        )
        return layout.viewRect(cameraPath.camera(at: editor.playhead))
    }

    var body: some View {
        let take = editor.take
        let active = take.activeRedactions(at: editor.playhead)
        if !active.isEmpty {
            let layout = ShapeLayout(shape: take.currentShape, recordingSize: take.size, padding: take.look.padding)
            let viewRect = activeViewRect(for: take, layout: layout)
            let projectedRecording = RedactionOverlayMath.projectedRecordingRect(
                recordingRect: layout.recordingRect,
                viewRect: viewRect,
                canvasWidth: layout.canvas.width
            )
            let stageScale = stageSize.width / max(layout.canvas.width, 1)

            ZStack(alignment: .topLeading) {
                ForEach(Array(active.enumerated()), id: \.element.id) { index, region in
                    let box = RedactionOverlayMath.stageRect(
                        for: region.rect,
                        recordingRect: projectedRecording,
                        stageScale: stageScale
                    )
                    regionView(region, index: index, total: active.count, box: box, selected: editor.selectedRedaction == region.id,
                               recordingRect: projectedRecording, stageScale: stageScale)
                }
            }
            .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
            .onDisappear { cancelGestureIfNeeded() }
        }
    }

    private func cancelGestureIfNeeded() {
        if dragStart != nil {
            dragStart = nil
            editor.endGesture()
        }
    }

    private func regionView(_ region: RedactionRegion, index: Int, total: Int, box: CGRect, selected: Bool,
                            recordingRect: CGRect, stageScale: Double) -> some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.black.opacity(selected ? 0.5 : 0.45), lineWidth: selected ? 3 : 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            selected ? Theme.tape.color : .white.opacity(0.85),
                            style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: [4, 4])
                        )
                )
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.001)))
                .frame(width: box.width, height: box.height)
                .pointerStyle(.grabIdle)
                .onTapGesture { editor.selectRedaction(region.id) }
                .gesture(dragGesture(region) { start, translation in
                    RedactionOverlayMath.normalizedRect(movedBy: translation, from: start,
                                                        recordingRect: recordingRect, stageScale: stageScale)
                })

            if selected {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Theme.tape.color)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white, lineWidth: 1))
                    .frame(width: 12, height: 12)
                    .offset(x: 4, y: 4)
                    .pointerStyle(.frameResize(position: .bottomTrailing))
                    .onTapGesture {}
                    .gesture(dragGesture(region) { start, translation in
                        RedactionOverlayMath.normalizedRect(resizedBy: translation, from: start,
                                                            recordingRect: recordingRect, stageScale: stageScale)
                    })
            }
        }
        .offset(x: box.minX, y: box.minY)
        .accessibilityElement()
        .accessibilityLabel(
            "Privacy blur \(index + 1) of \(total), \(TimeText.clock(region.start)) to \(TimeText.clock(region.end))"
                + (selected ? ", selected" : "")
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func dragGesture(
        _ region: RedactionRegion,
        transform: @escaping (CGRect, CGSize) -> CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("stage"))
            .onChanged { value in
                let initial: CGRect
                if let dragStart, dragStart.id == region.id {
                    initial = dragStart.rect
                } else {
                    editor.selectRedaction(region.id)
                    editor.beginGesture()
                    initial = region.rect
                    dragStart = (region.id, region.rect)
                }
                editor.updateRedaction(region.id, rect: transform(initial, value.translation))
            }
            .onEnded { _ in
                dragStart = nil
                editor.endGesture()
            }
    }
}
