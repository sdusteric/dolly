import CoreGraphics
import Foundation
import Testing
@testable import DollyCore

@MainActor @Suite struct IdleSpeedDetectorTests {
    private func sampleTake(duration: Double = 20) -> Take {
        Take(
            name: "idle-test", target: .display, size: CGSize(width: 1000, height: 800),
            pixelScale: 1, fps: 60, duration: duration
        )
    }

    @Test func suggestsGapsAroundZoomsAndCaptionsWithMargin() {
        var take = sampleTake(duration: 20)
        take.zooms = [
            Zoom(start: 2, end: 5, aim: CGPoint(x: 500, y: 400), depth: 1.5, mode: .hold,
                 moveIn: 0.3, moveOut: 0.3, source: .auto, clickIDs: [], name: "Z1")
        ]
        take.captions = CaptionTrack(source: .voice, locale: "en-US", items: [
            Caption(start: 12, end: 14, text: "Hello")
        ])

        let suggested = IdleSpeedDetector.suggest(for: take, pointer: nil)
        #expect(suggested.count == 2)
        #expect(approx(suggested[0].start, 5.4))
        #expect(approx(suggested[0].end, 11.6))
        #expect(approx(suggested[1].start, 14.4))
        #expect(approx(suggested[1].end, 20.0))
        #expect(suggested.allSatisfy { $0.speed == .fast(4) })
    }

    @Test func pointerMovementPreventsIdleWhileStationaryAllowsIt() {
        let log = makeLog(presses: [], until: 12) { t in
            if t >= 3, t <= 6 {
                return (Float(200 + (t - 3) * 100), 300)
            }
            return (t < 3 ? 200 : 500, 300)
        }
        let path = PointerPath(samples: log, geometry: bigDisplay, clicks: [], recordingStartHost: 0, look: Look())
        let take = sampleTake(duration: 12)
        let suggested = IdleSpeedDetector.suggest(for: take, pointer: path)

        #expect(suggested.count == 2)
        #expect(suggested[0].start == 0)
        #expect(suggested[0].end <= 2.7)
        #expect(suggested[1].start >= 6.3)
        #expect(suggested[1].end == 12)
    }

    @Test func applyIdleSpeedsIsIdempotentAndSingleUndoStep() {
        var take = sampleTake(duration: 20)
        take.zooms = [
            Zoom(start: 3, end: 6, aim: CGPoint(x: 500, y: 400), depth: 1.5, mode: .hold,
                 moveIn: 0.3, moveOut: 0.3, source: .auto, clickIDs: [], name: "Z1")
        ]
        let editor = EditorModel(take: take, pointer: nil)
        editor.addCut(at: 10)
        let existingCount = editor.take.speedRegions.count

        let initialCount = editor.suggestedIdleSpeeds.count
        #expect(initialCount >= 2)

        let added = editor.applyIdleSpeeds()
        #expect(added == initialCount)
        #expect(editor.take.speedRegions.count == existingCount + added)
        #expect(editor.suggestedIdleSpeeds.isEmpty)
        #expect(editor.applyIdleSpeeds() == 0)

        let regions = editor.take.speedRegions
        for i in 1..<regions.count {
            #expect(regions[i - 1].end <= regions[i].start + 1e-9)
        }

        editor.undo()
        #expect(editor.take.speedRegions.count == existingCount)
        #expect(editor.suggestedIdleSpeeds.count == initialCount)
    }

    @Test func detectsSlowContinuousPointerMotionAndRejectsFullTakeCut() {
        let slowLog = makeLog(presses: [], until: 10) { t in
            (Float(100 + 15 * t), 300)
        }
        let slowPath = PointerPath(samples: slowLog, geometry: bigDisplay, clicks: [], recordingStartHost: 0, look: Look())
        let take = sampleTake(duration: 10)
        #expect(IdleSpeedDetector.suggest(for: take, pointer: slowPath).isEmpty)

        let editor = EditorModel(take: take, pointer: nil)
        #expect(editor.applyIdleSpeeds(.cut) == 0)
        #expect(editor.take.speedRegions.isEmpty)
    }

    @Test func importedTakeNeverSuggestsIdleSpeedUps() {
        let imported = Take(
            name: "clip", target: .imported, size: CGSize(width: 1920, height: 1080),
            pixelScale: 1, fps: 30, duration: 20
        )
        #expect(IdleSpeedDetector.suggest(for: imported, pointer: nil).isEmpty)
        let editor = EditorModel(take: imported, pointer: nil)
        #expect(editor.suggestedIdleSpeeds.isEmpty)
        #expect(editor.applyIdleSpeeds() == 0)
    }
}
