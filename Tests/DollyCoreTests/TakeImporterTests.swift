import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import DollyCore

@Suite struct TakeImporterTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeMP4(seconds: Double, size: CGSize = CGSize(width: 640, height: 360), to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: Int(size.width), height: Int(size.height))
        ))
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        let fps = 30
        let count = max(1, Int((seconds * Double(fps)).rounded()))
        let frame = try SyntheticFrames.solid(width: Int(size.width), height: Int(size.height), shade: 0x40)
        for i in 0..<count {
            try await receiver.append(frame, with: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    @Test func importsMP4IntoTakeStoreWithOriginalShapeAndUniqueName() async throws {
        let root = try makeTempDir("dolly-import-ok")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Launch Clip.mp4")
        try await writeMP4(seconds: 2.0, size: CGSize(width: 640, height: 360), to: source)

        let paths = DollyPaths(environment: ["DOLLY_HOME": root.path(percentEncoded: false)])
        let store = TakeStore(paths: paths)
        let take = try await TakeImporter.importVideo(from: source, into: store, usedNames: ["Launch Clip"])
        #expect(take.target == .imported)
        #expect(take.shape == .original)
        #expect(take.pixelScale == 1)
        #expect(take.size == CGSize(width: 640, height: 360))
        #expect(abs(take.duration - 2.0) < 0.1)
        #expect(take.trim == 0...take.duration)
        #expect(take.name == "Launch Clip 2")

        let folder = store.folder(for: take.id)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: TakeStore.movieName).path))
        let loaded = try store.load(folder)
        #expect(loaded.id == take.id && loaded.target == .imported && loaded.shape == .original)
    }

    @Test func rejectsUnsupportedDirectorySymlinkCorruptAndShortWithoutOrphans() async throws {
        let root = try makeTempDir("dolly-import-reject")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DollyPaths(environment: ["DOLLY_HOME": root.path(percentEncoded: false)])
        let takesRoot = paths.takesFolder
        let store = TakeStore(paths: paths)

        // 1. Unsupported extension
        let txt = root.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: txt)
        await #expect(throws: TakeImporter.ImportError.unsupportedFile("notes.txt")) {
            _ = try await TakeImporter.importVideo(from: txt, into: store)
        }

        // 2. Directory with .mov extension
        let fakeDir = root.appending(path: "folder.mov")
        try FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)
        await #expect(throws: TakeImporter.ImportError.notRegularFile("folder.mov")) {
            _ = try await TakeImporter.importVideo(from: fakeDir, into: store)
        }

        // 3. Symlink to a real video
        let real = root.appending(path: "real.mp4")
        try await writeMP4(seconds: 1.5, to: real)
        let link = root.appending(path: "alias.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        await #expect(throws: TakeImporter.ImportError.notRegularFile("alias.mp4")) {
            _ = try await TakeImporter.importVideo(from: link, into: store)
        }

        // 4. Corrupt / empty file with .mp4 extension
        let corrupt = root.appending(path: "broken.mp4")
        try Data([0, 1, 2, 3]).write(to: corrupt)
        await #expect(throws: TakeImporter.ImportError.unreadableVideo("broken.mp4")) {
            _ = try await TakeImporter.importVideo(from: corrupt, into: store)
        }

        // 5. Video shorter than 0.5 s
        let short = root.appending(path: "blip.mp4")
        try await writeMP4(seconds: 0.2, to: short)
        await #expect(throws: TakeImporter.ImportError.tooShort) {
            _ = try await TakeImporter.importVideo(from: short, into: store)
        }

        // No orphan or staging folders left in store.
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: takesRoot.path)) ?? []
        #expect(contents.isEmpty)
    }

    @Test func shortensLongNamesHandlesBlankStemsUppercaseAndSweepsStaging() async throws {
        let root = try makeTempDir("dolly-import-edge")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DollyPaths(environment: ["DOLLY_HOME": root.path(percentEncoded: false)])
        let store = TakeStore(paths: paths)

        let longStem = String(repeating: "very long clip name ", count: 5)
        let longURL = root.appending(path: "\(longStem).MP4")
        try await writeMP4(seconds: 1.0, to: longURL)
        let longTake = try await TakeImporter.importVideo(from: longURL, into: store)
        #expect(longTake.name.count <= TakeName.maxLength)

        let blankURL = root.appending(path: "   .mov")
        try await writeMP4(seconds: 1.0, to: blankURL)
        let blankTake = try await TakeImporter.importVideo(from: blankURL, into: store)
        #expect(blankTake.name == "Imported video")

        // Hidden staging folders are swept without touching real takes.
        let stale = paths.takesFolder.appending(path: "\(TakeImporter.stagingPrefix)\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        TakeImporter.sweepStaging(in: paths.takesFolder)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(store.list().count == 2)
    }
}
