import CoreGraphics
import Foundation
import Testing
@testable import DollyCore
@testable import DollyUI

/// The preview player on a real fixture movie. Nothing is shown and nothing plays.
@MainActor @Suite struct PreviewPlayerTests {
    @Test func exportPlatesHaveEveryShapeAtItsSize() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dolly-preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await SyntheticTake.writeMovie(seconds: 2, fps: 30, variableRate: false, to: folder.appending(path: TakeStore.movieName))
        let take = Take(name: "Plates", target: .display, size: CGSize(width: 1440, height: 900), pixelScale: 1, fps: 30, duration: 2)
        let editor = EditorModel(take: take, pointer: nil)
        editor.playhead = 1
        let preview = PreviewPlayer()
        preview.load(editor: editor, folder: folder)
        defer { preview.unload() }
        let stills = await preview.outputStills()
        #expect(Set(stills.keys) == Set(ShapePreset.allCases))
        for shape in ShapePreset.allCases {
            let size = shape.pixelSize(recording: take.size)
            #expect(stills[shape]?.width == size.width && stills[shape]?.height == size.height, "\(shape)")
        }
        let compact = await preview.outputStills(platePixels: CGSize(width: 480, height: 480))
        #expect(Set(compact.keys) == Set(ShapePreset.allCases))
        for shape in ShapePreset.allCases {
            let image = try #require(compact[shape])
            #expect(image.width <= 480 && image.height <= 480, "\(shape)")
        }
    }

    @Test func renderScaleMatchesStagePixelsAndQuantizes() {
        let canvas = CGSize(width: 1920, height: 1080)
        // Before layout is known, defaults to 1x instead of over-rendering 4K.
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: .zero, backingScale: 2) == 1.0)
        // Typical 1440x900 Retina window stage (~750x420 pt -> 1500x840 px): 1.0x is sharp and 4x cheaper than 2.0x.
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: CGSize(width: 750, height: 420), backingScale: 2) == 1.0)
        // Expanded Retina stage (~1360x580 pt -> 2720x1160 px): aspect-fit height needs 1160/1080 = 1.074 -> 1.25x.
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: CGSize(width: 1360, height: 580), backingScale: 2) == 1.25)
        // Portrait 9:16 in a wide 1000x500 @2x stage aspect-fits height (1000/1920 = 0.52 -> 0.75x, never 2.0x).
        #expect(PreviewPlayer.renderScale(canvas: CGSize(width: 1080, height: 1920),
                                          stagePoints: CGSize(width: 1000, height: 500), backingScale: 2) == 0.75)
        // Very large 5K stage caps at 2.0x; non-Retina caps at 1.0x; tiny stage floors at 0.5x.
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: CGSize(width: 2400, height: 1350), backingScale: 2) == 2.0)
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: CGSize(width: 2400, height: 1350), backingScale: 1) == 1.0)
        #expect(PreviewPlayer.renderScale(canvas: canvas, stagePoints: CGSize(width: 200, height: 112), backingScale: 1) == 0.5)
    }

    @Test func seekCoalescerHandlesRapidScrubBackResetAndAbort() throws {
        var c = SeekCoalescer()
        let firstReq = c.request(to: 1.0, exact: false)
        let first = try #require(firstReq)
        #expect(first.time == 1.0 && !first.exact && c.isSeeking)

        // Scrub 1.0 -> 2.0 -> 1.0 while seek to 1.0 is in flight: must queue 1.0 (not drop it).
        let q1 = c.request(to: 2.0, exact: false)
        #expect(q1 == nil)
        #expect(c.pending?.time == 2.0)
        let q2 = c.request(to: 1.0, exact: true)
        #expect(q2 == nil)
        #expect(c.pending?.time == 1.0 && c.pending?.exact == true)

        // Completing the first seek dispatches the queued 1.0 exact seek.
        let secondReq = c.complete(generation: first.generation, finished: true)
        let second = try #require(secondReq)
        #expect(second.time == 1.0 && second.exact)

        // Aborted seek with no pending resets lastSeek so a retry to 1.0 is accepted.
        let aborted = c.complete(generation: second.generation, finished: false)
        #expect(aborted == nil)
        #expect(!c.isSeeking && c.lastSeek == -1)
        let retryReq = c.request(to: 1.0, exact: true)
        let retry = try #require(retryReq)
        #expect(retry.time == 1.0)

        // Reset invalidates in-flight generation.
        c.reset()
        let stale = c.complete(generation: retry.generation, finished: true)
        #expect(!c.isSeeking && stale == nil)
    }

    @Test func fastEditKeepsPlayerItemAndStructuralEditReplacesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dolly-preview-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await SyntheticTake.writeMovie(seconds: 2, fps: 30, variableRate: false, to: folder.appending(path: TakeStore.movieName))
        let take = Take(name: "Live", target: .display, size: CGSize(width: 1440, height: 900), pixelScale: 1, fps: 30, duration: 2)
        let editor = EditorModel(take: take, pointer: nil)
        let preview = PreviewPlayer()
        preview.stageResized(CGSize(width: 750, height: 420))
        preview.load(editor: editor, folder: folder)
        defer { preview.unload() }

        // Wait for initial item installation.
        for _ in 0..<40 where preview.player?.currentItem == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let item = try #require(preview.player?.currentItem)
        let initialComposition = item.videoComposition

        // Adding a blur is a composition-only edit: must keep the same AVPlayerItem and swap videoComposition.
        editor.addRedaction(at: 0.5)
        preview.takeChanged()
        for _ in 0..<40 where preview.player?.currentItem?.videoComposition === initialComposition {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(preview.player?.currentItem === item)
        #expect(preview.player?.currentItem?.videoComposition !== initialComposition)

        // Resizing stage across a scale bucket (e.g. 4:5 portrait) produces even integer renderSize.
        editor.setShape(.portrait4x5)
        preview.stageResized(CGSize(width: 500, height: 500))
        preview.takeChanged()
        for _ in 0..<40 where preview.player?.currentItem?.videoComposition?.renderSize.height ?? 0 <= preview.player?.currentItem?.videoComposition?.renderSize.width ?? 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let renderSize = try #require(preview.player?.currentItem?.videoComposition?.renderSize)
        #expect(Int(renderSize.width) % 2 == 0 && Int(renderSize.height) % 2 == 0)

        // Structural edit (trim) replaces AVPlayerItem cleanly.
        editor.setTrim(0.2...1.8)
        preview.takeChanged()
        for _ in 0..<60 where preview.player?.currentItem === item {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(preview.player?.currentItem != nil && preview.player?.currentItem !== item)
    }
}
