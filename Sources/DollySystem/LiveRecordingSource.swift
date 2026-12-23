import AppKit
import AVFoundation
import CoreMedia
import DollyCore
import Foundation
import ScreenCaptureKit

/// Records with ScreenCaptureKit into `MasterWriter` (spec 4.2): the real pointer hidden, frames
/// kept with their own timestamps. Never used by tests or tools; only the configuration builder is.
/// `@unchecked Sendable`: `state` is only read or written under `lock`.
public final class LiveRecordingSource: NSObject, RecordingSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct Frame: @unchecked Sendable {
        let buffer: CVReadOnlyPixelBuffer
        let time: CMTime
    }

    private struct State {
        var stream: SCStream?
        var continuation: AsyncStream<Frame>.Continuation?
        var consumer: Task<Void, any Error>?
        var firstPTS: CMTime?
        var lastPTS: CMTime?
        var events: (@Sendable (RecordingEvent) -> Void)?
        var fps = 60
        /// Seconds from the first frame to the stop request, set by stop() before the writer finishes.
        var end: Double?
        /// system.m4a, when the plan records system audio. A failure here drops the sound, never the take.
        var audioWriter: AVAssetWriter?
        var audioReceiver: AVAssetWriterInput.SampleBufferReceiver?
        var audioFirst: Double?
    }

    private let lock = NSLock()
    private var state = State()
    private let queue = DispatchQueue(label: "dev.sdusteric.dolly.capture", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "dev.sdusteric.dolly.capture.audio", qos: .userInitiated)

    override public init() { super.init() }

    /// The SCStream configuration for a plan. `displayFrame` is the recorded display in global
    /// points, for the area's display-local, top-left source rect.
    public static func streamConfiguration(for plan: RecordingPlan, displayFrame: CGRect) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = plan.pixelSize.width
        c.height = plan.pixelSize.height
        if plan.target == .area {
            c.sourceRect = CGRect(x: plan.globalRect.minX - displayFrame.minX, y: displayFrame.maxY - plan.globalRect.maxY,
                                  width: plan.globalRect.width, height: plan.globalRect.height)
        }
        c.scalesToFit = plan.target == .window
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(plan.fps))
        c.queueDepth = plan.queueDepth
        c.showsCursor = plan.showsCursor
        c.ignoreShadowsSingleWindow = true
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorSpaceName = CGColorSpace.itur_709
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.captureDynamicRange = .SDR
        if plan.systemAudio {
            c.capturesAudio = true
            c.excludesCurrentProcessAudio = true
            c.sampleRate = 48_000
            c.channelCount = 2
        }
        return c
    }

    public func start(plan: RecordingPlan, movieURL: URL, events: @escaping @Sendable (RecordingEvent) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == plan.displayID }) ?? content.displays.first else {
            throw RecordingSourceError.couldNotStart("no display")
        }
        let filter: SCContentFilter
        if plan.target == .window {
            guard let window = content.windows.first(where: { $0.windowID == plan.windowID }) else {
                throw RecordingSourceError.couldNotStart("the window is no longer on screen")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        }
        let configuration = Self.streamConfiguration(for: plan, displayFrame: CGDisplayBounds(display.displayID).flippedToGlobal)
        let writer = try MasterWriter(url: movieURL, pixelSize: plan.pixelSize, fps: plan.fps, realTime: true)
        let (frames, continuation) = AsyncStream<Frame>.makeStream(bufferingPolicy: .bufferingNewest(plan.queueDepth * 4))
        let consumer = Task { [self] in
            do {
                for await frame in frames { try await writer.append(frame.buffer, at: frame.time) }
                try await writer.finish(endingAt: lock.withLock { state.end })
            } catch {
                // Surface writer failures immediately so recording stops instead of dropping frames silently.
                let events = lock.withLock { () -> (@Sendable (RecordingEvent) -> Void)? in
                    state.continuation?.finish()
                    let callback = state.events
                    state.events = nil
                    return callback
                }
                events?(.stopped(.streamFailed))
                throw error
            }
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        let sound = plan.systemAudio ? Self.audioWriter(beside: movieURL) : nil
        lock.withLock {
            state = State(stream: stream, continuation: continuation, consumer: consumer, events: events, fps: plan.fps,
                          audioWriter: sound?.writer, audioReceiver: sound?.receiver)
        }
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if sound != nil { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
            try await stream.startCapture()
        } catch {
            // Nothing was written: end the consumer so neither it nor the writer is left waiting.
            continuation.finish()
            consumer.cancel()
            lock.withLock { state = State() }
            throw error
        }
    }

    public func stop(atHostTime hostTime: Double) async throws -> RecordingResult {
        let (stream, continuation, consumer) = lock.withLock { (state.stream, state.continuation, state.consumer) }
        guard let stream, let consumer else { throw RecordingSourceError.notRecording }
        try? await stream.stopCapture()
        let (first, end) = lock.withLock {
            let s = state
            let first = s.firstPTS?.seconds ?? hostTime, last = s.lastPTS?.seconds ?? first
            // A still screen sends no frames, so the take runs to the stop request, not the last frame.
            let end = max(last - first + 1 / Double(s.fps), hostTime - first)
            state.end = end
            return (first, end)
        }
        continuation?.finish()
        let audioFirst = await finishAudio()
        try await consumer.value
        return RecordingResult(duration: end, startHost: first, systemAudioStart: audioFirst)
    }

    /// AAC at 48 kHz stereo into system.m4a beside the movie, or nil when the writer cannot start.
    static func audioWriter(beside movieURL: URL) -> (writer: AVAssetWriter, receiver: AVAssetWriterInput.SampleBufferReceiver)? {
        let url = movieURL.deletingLastPathComponent().appending(path: TakeStore.systemAudioName)
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return nil }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000,
        ])
        guard writer.canAdd(input) else { return nil }
        return (writer, writer.inputReceiver(for: input))
    }

    /// Closes system.m4a on the audio queue, so no sample lands after `finish`. Returns the
    /// host time of its first sample, or nil (and no file) when nothing was written.
    private func finishAudio() async -> Double? {
        let writer: AVAssetWriter? = await withCheckedContinuation { done in
            audioQueue.async { [self] in
                let (writer, receiver) = lock.withLock {
                    defer {
                        state.audioWriter = nil
                        state.audioReceiver = nil
                    }
                    return (state.audioWriter, state.audioReceiver)
                }
                guard let writer, let receiver, writer.status == .writing else {
                    if let writer { try? FileManager.default.removeItem(at: writer.outputURL) }
                    return done.resume(returning: nil)
                }
                receiver.finish()
                done.resume(returning: writer)
            }
        }
        guard let writer else { return nil }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: writer.outputURL)
            return nil
        }
        return lock.withLock { state.audioFirst }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { return appendAudio(sampleBuffer) }
        guard type == .screen, sampleBuffer.isValid, Self.isComplete(sampleBuffer),
              let image = sampleBuffer.imageBuffer else { return }
        let pts = sampleBuffer.presentationTimeStamp
        lock.lock()
        let isFirst = state.firstPTS == nil
        if isFirst { state.firstPTS = pts }
        state.lastPTS = pts
        let first = state.firstPTS ?? pts, continuation = state.continuation, events = state.events
        lock.unlock()
        if isFirst { events?(.started(hostTime: pts.seconds)) }
        // ScreenCaptureKit hands over the buffer; the read-only wrapper keeps it alive for the writer.
        nonisolated(unsafe) let pixels = image
        continuation?.yield(Frame(buffer: CVReadOnlyPixelBuffer(unsafeBuffer: pixels), time: pts - first))
    }

    /// On `audioQueue`. Sample times are on the host clock, like the screen's.
    private func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid else { return }
        let (writer, receiver) = lock.withLock { (state.audioWriter, state.audioReceiver) }
        guard let writer, let receiver else { return }
        let pts = sampleBuffer.presentationTimeStamp
        if writer.status == .unknown {
            do {
                try writer.start()
            } catch {
                return
            }
            writer.startSession(atSourceTime: pts)
            lock.withLock { state.audioFirst = pts.seconds }
        }
        guard writer.status == .writing else { return }
        nonisolated(unsafe) let buffer = sampleBuffer
        _ = try? receiver.appendImmediately(CMReadySampleBuffer(unsafeBuffer: buffer))
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let events = lock.withLock { state.events }
        let code = (error as NSError).code
        events?(.stopped(code == SCStreamError.Code.userStopped.rawValue ? .user : .streamFailed))
    }

    /// Only frames with new content; idle and blank status frames carry no image worth writing.
    static func isComplete(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }
}

extension CGRect {
    /// CoreGraphics display bounds are top-left of the main display; global points are bottom-left.
    var flippedToGlobal: CGRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: minX, y: mainHeight - maxY, width: width, height: height)
    }
}
