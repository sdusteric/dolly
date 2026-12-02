import CoreGraphics
import Foundation
import Testing
@testable import DollyCore

@MainActor @Suite struct AutoReframerTests {
    private let geometry1080p = RecordingGeometry(
        target: .display,
        recordingRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        windowFrames: [],
        size: CGSize(width: 1920, height: 1080)
    )

    private func sampleTake(duration: Double = 12, shape: ShapePreset = .tall9x16) -> Take {
        var take = Take(
            name: "reframe-test",
            target: .display,
            size: CGSize(width: 1920, height: 1080),
            pixelScale: 1,
            fps: 60,
            duration: duration
        )
        take.shape = shape
        return take
    }

    @Test func wideShapesNeedNoReframe() {
        let log = makeLog(presses: [], until: 6)
        let pointer = PointerPath(samples: log, geometry: geometry1080p, clicks: [], recordingStartHost: 0, look: Look())
        let original = sampleTake(duration: 6, shape: .original)
        let wide = sampleTake(duration: 6, shape: .wide16x9)

        #expect(AutoReframer.recommendedDepth(shape: .original, recordingSize: original.size, padding: original.look.padding) == nil)
        #expect(AutoReframer.recommendedDepth(shape: .wide16x9, recordingSize: wide.size, padding: wide.look.padding) == nil)
        #expect(AutoReframer.suggest(for: original, pointer: pointer).isEmpty)
        #expect(AutoReframer.suggest(for: wide, pointer: pointer).isEmpty)
    }

    @Test func tallShapeSuggestsFollowZoomsInUncoveredGaps() {
        let log = makeLog(presses: [], until: 12) { t in
            t < 6 ? (320, 420) : (1520, 620)
        }
        let pointer = PointerPath(samples: log, geometry: geometry1080p, clicks: [], recordingStartHost: 0, look: Look())
        var take = sampleTake(duration: 12, shape: .tall9x16)
        take.zooms = [
            Zoom(start: 4, end: 7, aim: CGPoint(x: 960, y: 540), depth: 2.0, mode: .hold,
                 moveIn: 0.4, moveOut: 0.4, source: .manual, clickIDs: [], name: "Manual")
        ]

        let suggested = AutoReframer.suggest(for: take, pointer: pointer)
        #expect(suggested.count == 2)
        #expect(approx(suggested[0].start, 0) && approx(suggested[0].end, 4))
        #expect(approx(suggested[1].start, 7) && approx(suggested[1].end, 12))
        #expect(suggested.allSatisfy { $0.mode == .follow && approx($0.depth, 2.4) && $0.name == "Auto-frame 9:16" })
    }

    @Test func shortGapsAreSkipped() {
        let log = makeLog(presses: [], until: 8)
        let pointer = PointerPath(samples: log, geometry: geometry1080p, clicks: [], recordingStartHost: 0, look: Look())
        var take = sampleTake(duration: 8, shape: .tall9x16)
        take.zooms = [
            Zoom(start: 0.6, end: 8.0, aim: CGPoint(x: 960, y: 540), depth: 2.0, mode: .hold,
                 moveIn: 0.2, moveOut: 0.2, source: .manual, clickIDs: [], name: "Full")
        ]

        #expect(AutoReframer.suggest(for: take, pointer: pointer).isEmpty)
    }

    @Test func applyAutoReframeIsSingleUndoAndIdempotent() {
        let log = makeLog(presses: [], until: 12)
        let pointer = PointerPath(samples: log, geometry: geometry1080p, clicks: [], recordingStartHost: 0, look: Look())
        var take = sampleTake(duration: 12, shape: .tall9x16)
        let manual = Zoom(start: 4, end: 7, aim: CGPoint(x: 960, y: 540), depth: 2.0, mode: .hold,
                          moveIn: 0.4, moveOut: 0.4, source: .manual, clickIDs: [], name: "Manual")
        take.zooms = [manual]

        let editor = EditorModel(take: take, pointer: pointer)
        #expect(editor.suggestedAutoReframe.count == 2)

        let added = editor.applyAutoReframe()
        #expect(added == 2)
        #expect(editor.take.zooms.count == 3)
        #expect(editor.suggestedAutoReframe.isEmpty)
        #expect(editor.applyAutoReframe() == 0)

        for i in 1..<editor.take.zooms.count {
            #expect(editor.take.zooms[i - 1].end <= editor.take.zooms[i].start + 1e-9)
        }

        editor.undo()
        #expect(editor.take.zooms == [manual])
        #expect(editor.suggestedAutoReframe.count == 2)
    }

    @Test func cameraPathTracksPointerAcrossAutoReframedClip() {
        let log = makeLog(presses: [], until: 10) { t in
            t < 4 ? (300, 540) : (1600, 540)
        }
        let pointer = PointerPath(samples: log, geometry: geometry1080p, clicks: [], recordingStartHost: 0, look: Look())
        let take = sampleTake(duration: 10, shape: .tall9x16)
        let zooms = AutoReframer.suggest(for: take, pointer: pointer)
        let layout = ShapeLayout(shape: .tall9x16, recordingSize: take.size, padding: take.look.padding)
        let path = CameraPath(zooms: zooms, layout: layout, pointer: { t in pointer.position(at: t) }, duration: take.duration)

        let earlyX = path.camera(at: 2.0).center.x
        let lateX = path.camera(at: 8.0).center.x
        #expect(lateX > earlyX + 200)
        let view = layout.viewRect(path.camera(at: 8.0))
        #expect(view.contains(layout.canvasPoint(CGPoint(x: 1600, y: 540))))
    }
}
