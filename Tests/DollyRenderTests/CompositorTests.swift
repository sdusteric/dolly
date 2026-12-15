import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import Testing
@testable import DollyCore
@testable import DollyRender

@Suite struct CompositorTests {
    func fixture() async throws -> (Take, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dolly-comp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await SyntheticTake.writeMovie(seconds: 3, fps: 60, variableRate: true, to: folder.appending(path: TakeStore.movieName))
        let take = Take(name: "Fixture", target: .display, size: CGSize(width: 1440, height: 900), pixelScale: 1, fps: 60, duration: 3)
        return (take, folder)
    }

    @Test func syntheticMovieIsVariableRate() async throws {
        let (_, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: folder.appending(path: TakeStore.movieName))
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var frames = 0
        while let sample = try await provider.next() { frames += sample.sampleCount }
        #expect(frames > 100 && frames < 150)   // 3 s at 60 fps minus the still second
    }

    @Test func compositorRendersAThreeSecondFixture() async throws {
        let (take, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (asset, composition) = try await PlayerItemFactory.composition(take: take, folder: folder, shape: .wide16x9, fps: 60, pointer: nil)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        #expect(image.width == 1920 && image.height == 1080)
        // The compositor must not change colors: its center matches a plain decode of the same frame.
        let plain = AVAssetImageGenerator(asset: AVURLAsset(url: folder.appending(path: TakeStore.movieName)))
        let source = pixel(CIImage(cgImage: try await plain.image(at: CMTime(seconds: 0.9, preferredTimescale: 600)).image), 720, 450)
        let out = pixel(CIImage(cgImage: image), 960, 540)
        #expect(abs(out.r - source.r) <= 4 && abs(out.g - source.g) <= 4 && abs(out.b - source.b) <= 4)
        #expect(near(pixel(CIImage(cgImage: image), 10, 10), 0x3E4A4F, tol: 4))   // the background
    }

    /// The editor's preview renders at twice the canvas on a Retina screen, so a zoom shows the
    /// recording's own pixels instead of a stretched 1080p frame. Same picture, more pixels.
    @Test func previewRendersAtTwiceTheCanvas() async throws {
        let (take, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (asset, composition) = try await PlayerItemFactory.composition(take: take, folder: folder, shape: .wide16x9, fps: 60,
                                                                           pointer: nil, renderScale: 2)
        #expect(composition.renderSize == CGSize(width: 3840, height: 2160))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = CIImage(cgImage: try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image)
        #expect(image.extent.size == CGSize(width: 3840, height: 2160))
        #expect(near(pixel(image, 20, 20), 0x3E4A4F, tol: 4))
        // The recording's top-left corner sits where the 1x canvas puts it, doubled.
        let layout = ShapeLayout(shape: .wide16x9, recordingSize: take.size, padding: take.look.padding)
        let inside = CGPoint(x: (layout.recordingRect.minX + 40) * 2, y: (layout.recordingRect.minY + 40) * 2)
        #expect(!near(pixel(image, Int(inside.x), Int(inside.y)), 0x3E4A4F, tol: 4))
    }

    @Test func compositionHonorsTrim() async throws {
        var (take, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        take.trim = 0.5...2.5
        let (asset, composition) = try await PlayerItemFactory.composition(take: take, folder: folder, shape: .wide16x9, fps: 30, pointer: nil)
        #expect(approx(try await asset.load(.duration).seconds, 2.0, tol: 0.02))
        #expect(composition.frameDuration == CMTime(value: 1, timescale: 30))
    }

    @Test func orientationMapsAllEightTransforms() {
        #expect(DollyCompositor.orientation(for: .identity) == .up)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 100, ty: 0)) == .right)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 100, ty: 100)) == .down)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 100)) == .left)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 100, ty: 0)) == .upMirrored)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 100)) == .downMirrored)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)) == .leftMirrored)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 100, ty: 100)) == .rightMirrored)
        // Scaled and non-finite transforms must normalize cleanly without trapping.
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: 0, b: 2, c: -2, d: 0, tx: 200, ty: 0)) == .right)
        #expect(DollyCompositor.orientation(for: CGAffineTransform(a: .nan, b: 1, c: -1, d: 0, tx: 0, ty: 0)) == .up)
    }

    /// An imported portrait `.mp4` stored as a rotated landscape track (like iPhone video) renders
    /// upright in preview and exports upright with cuts and trim applied.
    @Test func importedRotatedMP4RendersAndExportsUpright() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dolly-rot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Write a 320x180 MP4 with a bright red stripe on the left edge (x < 80) and a 90 deg CW transform
        // so the display video is 180x320 portrait with the red stripe across the TOP edge.
        let srcURL = root.appending(path: "iphone-clip.mp4")
        let writer = try AVAssetWriter(outputURL: srcURL, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: 320, height: 180)
        ))
        let buf = try CVMutablePixelBuffer(CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: 320, height: 180)
        ))
        buf.withUnsafeBuffer { px in
            CVPixelBufferLockBaseAddress(px, [])
            defer { CVPixelBufferUnlockBaseAddress(px, []) }
            let base = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(px)
            for y in 0..<180 {
                let row = base + y * bpr
                for x in 0..<320 {
                    let isRed = x < 80
                    row[x * 4 + 0] = isRed ? 10 : 220   // B
                    row[x * 4 + 1] = isRed ? 10 : 40    // G
                    row[x * 4 + 2] = isRed ? 230 : 20   // R
                    row[x * 4 + 3] = 255                // A
                }
            }
        }
        let readOnly = CVReadOnlyPixelBuffer(buf)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<90 {
            try await receiver.append(readOnly, with: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }

        let store = TakeStore(paths: DollyPaths(environment: ["DOLLY_HOME": root.path(percentEncoded: false)]))
        var take = try await TakeImporter.importVideo(from: srcURL, into: store)
        #expect(take.size == CGSize(width: 180, height: 320))
        take.look.padding = 0
        take.look.corners = 0
        take.trim = 0.5...2.5
        take.speedRegions = [SpeedRegion(start: 1.0, end: 1.5, speed: .cut)]
        let folder = store.folder(for: take.id)

        // Verify compositor renders portrait with red at TOP and blue at BOTTOM.
        let (asset, composition) = try await PlayerItemFactory.composition(take: take, folder: folder, shape: .original, fps: 30, pointer: nil)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.videoComposition = composition
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let cg = try await gen.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image
        #expect(cg.height > cg.width)
        let ci = CIImage(cgImage: cg)
        let topPx = pixel(ci, cg.width / 2, cg.height / 8)
        let botPx = pixel(ci, cg.width / 2, cg.height * 7 / 8)
        #expect(topPx.r > 180 && topPx.b < 60)
        #expect(botPx.b > 170 && botPx.r < 60)

        // Verify export works end-to-end on the imported MP4 with trim + cut.
        let outDir = root.appending(path: "exports")
        let exported = try await Exporter().export(
            ExportPlan(take: take, shape: .original, fps: 30, folder: outDir),
            takeFolder: folder, pointer: nil, progress: { _ in }
        )
        let probe = await VideoProbe.probe(exported)
        #expect(probe.playable)
        #expect((probe.pixelSize?.height ?? 0) > (probe.pixelSize?.width ?? 0))
        #expect(approx(probe.durationSeconds, 1.5, tol: 0.1))

        // Verify poster is also upright (portrait).
        let posterURL = folder.appending(path: TakeStore.posterName)
        try await PosterMaker.poster(movie: folder.appending(path: TakeStore.movieName), at: 0.2, to: posterURL)
        let posterImage = try #require(CIImage(contentsOf: posterURL))
        #expect(posterImage.extent.height > posterImage.extent.width)
    }
}

func approx(_ a: Double, _ b: Double, tol: Double) -> Bool { abs(a - b) <= tol }
