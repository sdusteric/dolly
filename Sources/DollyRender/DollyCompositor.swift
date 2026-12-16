import AVFoundation
import CoreImage
import DollyCore
import Foundation
import ImageIO

/// What the compositor needs for every frame of one composition. Immutable after init, so it is
/// safe to hand to AVFoundation's render threads (the documented `@unchecked Sendable` boundary).
final class DollyInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    let composer: FrameComposer
    let camera: CameraPath
    let pointer: PointerPath?
    /// Composition time to take time, through the trim, cuts and speed-ups.
    let timeMap: TimeMap
    /// The webcam's track in the composition, and how to draw it.
    let webcam: (trackID: CMPersistentTrackID, track: CameraTrack)?
    let captions: CaptionTrack?
    let redactions: [RedactionRegion]
    /// Output pixels per canvas pixel. The scale is applied after composing, and Core Image folds it
    /// into how it samples the recording, so a zoom keeps a Retina recording's own detail.
    let renderScale: Double
    /// Source video track orientation from `AVAssetTrack.preferredTransform` (identity for Dolly recordings).
    let sourceOrientation: CGImagePropertyOrientation

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, composer: FrameComposer, camera: CameraPath,
         pointer: PointerPath?, timeMap: TimeMap, webcam: (trackID: CMPersistentTrackID, track: CameraTrack)? = nil,
         captions: CaptionTrack? = nil, redactions: [RedactionRegion], renderScale: Double = 1,
         sourceTransform: CGAffineTransform = .identity) {
        self.timeRange = timeRange
        self.trackID = trackID
        requiredSourceTrackIDs = [trackID, webcam?.trackID].compactMap { $0 }.map { NSNumber(value: $0) }
        self.composer = composer
        self.camera = camera
        self.pointer = pointer
        self.timeMap = timeMap
        self.webcam = webcam
        self.captions = captions
        self.redactions = redactions
        self.renderScale = renderScale
        self.sourceOrientation = DollyCompositor.orientation(for: sourceTransform)
    }
}

/// Renders Dolly's frames for both the preview player and the exporter, so what plays is what
/// exports (spec 5.2). AVFoundation calls it on its own threads; CIContext is thread-safe.
final class DollyCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    /// Frames are tagged BT.709 (the composition says so), so they are rendered in that space.
    static let outputSpace = CGColorSpace(name: CGColorSpace.coreMedia709)

    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ]

    /// Maps an `AVAssetTrack.preferredTransform` (top-left coordinates) to the EXIF orientation
    /// `CIImage.oriented(_:)` needs so rotated imported videos (e.g. iPhone portrait) render upright.
    static func orientation(for transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let vals = [transform.a, transform.b, transform.c, transform.d]
        guard vals.allSatisfy(\.isFinite) else { return .up }
        let sx = hypot(transform.a, transform.b)
        let sy = hypot(transform.c, transform.d)
        guard sx > 1e-6, sy > 1e-6 else { return .up }
        let a = Int((transform.a / sx).rounded()), b = Int((transform.b / sx).rounded())
        let c = Int((transform.c / sy).rounded()), d = Int((transform.d / sy).rounded())
        switch (a, b, c, d) {
        case (0, 1, -1, 0): return .right
        case (-1, 0, 0, -1): return .down
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? DollyInstruction,
              let source = request.sourceReadOnlyPixelBuffer(byTrackID: instruction.trackID) else {
            request.finish(with: CocoaError(.featureUnsupported))
            return
        }
        let output: CVMutablePixelBuffer
        do {
            output = try request.renderContext.makeMutablePixelBuffer()
        } catch {
            request.finish(with: error)
            return
        }
        let t = instruction.timeMap.source(at: request.compositionTime.seconds)
        let pointer = instruction.pointer
        let webcam = instruction.webcam.flatMap { $0.track.isVisible(at: t) ? $0 : nil }
        let webcamBuffer = webcam.flatMap { request.sourceReadOnlyPixelBuffer(byTrackID: $0.trackID) }
        let caption = instruction.captions?.caption(at: t)?.text
        let activeRedactions = instruction.redactions.filter { $0.isActive(at: t) }
        // Every buffer is only valid inside its closure, so the render happens in there.
        let canvas = instruction.composer.layout.canvas
        let outW = Double(output.size.width), outH = Double(output.size.height)
        let bounds = CGRect(x: 0, y: 0, width: outW, height: outH)
        let sx = outW / max(canvas.width, 1), sy = outH / max(canvas.height, 1)
        source.withUnsafeBuffer { sourceBuffer in
            let raw = CIImage(cvPixelBuffer: sourceBuffer)
            let recording = instruction.sourceOrientation == .up ? raw : raw.oriented(instruction.sourceOrientation)
            let frame = { (cameraFrame: CIImage?) in
                let composed = instruction.composer.compose(
                    recording: recording, camera: instruction.camera.camera(at: t),
                    pointer: pointer?.position(at: t).map { ($0, pointer?.shape(at: t) ?? .arrow) },
                    ring: pointer?.ring(at: t), cameraFrame: cameraFrame,
                    cameraState: webcam.map { ($0.track, instruction.camera.depthProgress(at: t)) }, caption: caption,
                    redactions: activeRedactions
                )
                return (sx == 1 && sy == 1) ? composed : composed.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
            if let webcamBuffer {
                webcamBuffer.withUnsafeBuffer { cameraBuffer in
                    let image = frame(CIImage(cvPixelBuffer: cameraBuffer))
                    output.withUnsafeBuffer { Self.context.render(image, to: $0, bounds: bounds, colorSpace: Self.outputSpace) }
                }
            } else {
                let image = frame(nil)
                output.withUnsafeBuffer { Self.context.render(image, to: $0, bounds: bounds, colorSpace: Self.outputSpace) }
            }
        }
        request.finish(withComposedPixelBuffer: CVReadOnlyPixelBuffer(output))
    }
}
