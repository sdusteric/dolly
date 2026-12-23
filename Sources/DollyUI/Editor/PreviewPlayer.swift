import AppKit
import AVFoundation
import DollyCore
import DollyRender
import Observation

/// Pure state machine for coalescing `AVPlayer.seek` calls so rapid timeline scrubbing never piles
/// up canceled decodes while guaranteeing the latest target time is always reached.
public struct SeekCoalescer: Sendable {
    public struct Request: Sendable, Equatable {
        public let time: Double
        public let exact: Bool
        public let generation: Int
    }

    public private(set) var isSeeking = false
    public private(set) var lastSeek = -1.0
    public private(set) var pending: (time: Double, exact: Bool)?
    public private(set) var generation = 0

    public init() {}

    /// Records a playback-driven time update while no user seek is in flight.
    public mutating func notePlaybackTime(_ t: Double) {
        lastSeek = t
    }

    /// Requests a seek to `t`. Returns a `Request` to dispatch immediately, or `nil` if the seek
    /// was queued behind an in-flight seek or skipped because the target matches the latest target.
    public mutating func request(to t: Double, exact: Bool, force: Bool = false) -> Request? {
        let reference = pending?.time ?? lastSeek
        guard force || abs(t - reference) > 0.0005 else { return nil }
        if isSeeking {
            let keepExact = exact || (pending?.exact ?? false)
            pending = (t, keepExact)
            return nil
        }
        isSeeking = true
        lastSeek = t
        return Request(time: t, exact: exact, generation: generation)
    }

    /// Completes an in-flight seek for `gen`. Returns the next queued `Request` if one arrived while
    /// seeking, or `nil` if idle (or if `gen` was invalidated by `reset()`).
    public mutating func complete(generation gen: Int, finished: Bool) -> Request? {
        guard generation == gen else { return nil }
        isSeeking = false
        if let next = pending {
            pending = nil
            isSeeking = true
            lastSeek = next.time
            return Request(time: next.time, exact: next.exact, generation: generation)
        }
        if !finished { lastSeek = -1 }
        return nil
    }

    /// Invalidates all in-flight and pending seeks (on item swap, unload, or starting playback).
    public mutating func reset() {
        generation += 1
        isSeeking = false
        pending = nil
        lastSeek = -1
    }
}

/// The preview (spec 5.2): an AVPlayer on the same composition the exporter uses, kept in step
/// with the editor's playhead, plus the recording frame at the playhead for Aim mode.
@MainActor
@Observable
public final class PreviewPlayer: PlaybackControlling {
    public private(set) var player: AVPlayer?
    public private(set) var isPlaying = false
    /// The recording at 1x with the look, for Aim mode.
    public private(set) var aimImage: CGImage?

    @ObservationIgnored private weak var editor: EditorModel?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var movie: URL?
    @ObservationIgnored private var recordingFrame: CGImage?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var fastRebuildTask: Task<Void, Never>?
    @ObservationIgnored private var fastRebuildGeneration = 0
    @ObservationIgnored private var fastRebuildPending = false
    @ObservationIgnored private var lastFastRebuild: ContinuousClock.Instant?
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var scrubSnapTask: Task<Void, Never>?
    /// The player item's asset; kept while an edit leaves its inputs alone.
    @ObservationIgnored private var takeAsset: PlayerItemFactory.TakeAsset?
    /// Composition time to take time, from the installed item.
    @ObservationIgnored private var map = TimeMap(trim: 0...0, regions: [])
    @ObservationIgnored private var seekState = SeekCoalescer()
    @ObservationIgnored private var lastObservedPlayhead = -1.0
    /// The stage's size in points, from StageView; both playback renderScale and Aim stills track it.
    @ObservationIgnored private var stagePoints = CGSize.zero
    @ObservationIgnored private var installedRenderScale = 0.0
    @ObservationIgnored private var frameNumber = 0
    @ObservationIgnored private var aimRequested: AimKey?
    @ObservationIgnored private var aimRenderer: LatestOnly<AimRequest, AimResult>?

    /// Minimum interval between fast composition-only preview updates while dragging blurs or sliders.
    private static let fastRebuildInterval: Duration = .milliseconds(33)
    /// Delay after scrubbing stops before snapping the paused frame to frame-exact `.zero` tolerance.
    private static let scrubSnapDelay: Duration = .milliseconds(90)
    /// Tolerance used while actively scrubbing so VideoToolbox returns frames smoothly.
    private static let scrubTolerance = CMTime(value: 1, timescale: 15)

    private struct AimKey: Equatable {
        let inputs: AimInputs
        let frame: Int
        let scale: Double
    }

    private struct AimRequest: Sendable {
        let take: Take
        let folder: URL?
        let recording: CGImage
        let playhead: Double
        let scale: Double
    }

    private struct AimResult: Sendable {
        let image: CGImage?
        let takeID: UUID
    }

    public init() {
        aimRenderer = LatestOnly(work: { request in
            AimResult(image: StillRenderer.render(take: request.take, folder: request.folder, recording: request.recording,
                                                  camera: nil, pointer: nil, ring: nil, scale: request.scale,
                                                  redactions: request.take.activeRedactions(at: request.playhead)),
                      takeID: request.take.id)
        }, deliver: { [weak self] result in
            // A still from the take that was open before never replaces this one's.
            guard let self, let image = result.image, self.editor?.take.id == result.takeID else { return }
            self.aimImage = image
        })
    }

    /// Quantized render scale matching the aspect-fitted stage's physical Retina pixels to the canvas.
    /// Avoids rendering 4K when the stage is smaller, while staying crisp on Retina and 5K displays.
    nonisolated public static func renderScale(canvas: CGSize, stagePoints: CGSize, backingScale: Double) -> Double {
        let maxScale = min(max(backingScale, 1), 2)
        guard stagePoints.width > 0, stagePoints.height > 0, canvas.width > 0, canvas.height > 0 else {
            return 1
        }
        let stageW = stagePoints.width * maxScale
        let stageH = stagePoints.height * maxScale
        let needed = min(stageW / canvas.width, stageH / canvas.height)
        // Quantize up to 0.25 steps so minor window resizes do not churn composition rebuilds.
        let quantized = (needed * 4).rounded(.up) / 4
        return min(max(quantized, 0.5), maxScale)
    }

    public func load(editor: EditorModel, folder: URL) {
        self.editor = editor
        self.folder = folder
        resetAim()
        cancelSeeks()
        cancelFastRebuild()
        lastObservedPlayhead = editor.playhead
        takeAsset = nil
        installedRenderScale = 0
        movie = folder.appending(path: TakeStore.movieName)
        rebuildStructural(after: .zero)
        watchPlayhead(editor)
    }

    /// From StageView. Rebuilds the composition when the quantized Retina scale changes, and redraws
    /// the Aim still if the stage grew.
    public func stageResized(_ size: CGSize) {
        stagePoints = size
        if let editor {
            let nextScale = currentRenderScale(for: editor.take)
            if installedRenderScale > 0, abs(nextScale - installedRenderScale) >= 0.24 {
                scheduleFastRebuild()
            }
            if editor.selectedZoom != nil { renderAim() }
        }
    }

    private func currentRenderScale(for take: Take) -> Double {
        let canvas = take.currentShape.pixelSize(recording: take.size)
        let backing = NSScreen.main?.backingScaleFactor ?? 2
        return Self.renderScale(canvas: CGSize(width: canvas.width, height: canvas.height),
                                stagePoints: stagePoints, backingScale: backing)
    }

    private func resetAim() {
        aimRenderer?.cancel()
        aimRequested = nil
        aimImage = nil
        recordingFrame = nil
    }

    private func cancelFastRebuild() {
        fastRebuildGeneration += 1
        fastRebuildTask?.cancel()
        fastRebuildTask = nil
        fastRebuildPending = false
    }

    private func cancelSeeks() {
        seekState.reset()
        scrubSnapTask?.cancel()
        scrubSnapTask = nil
    }

    /// The open take went to the Trash and no other take is left to show.
    public func unload() {
        pause()
        rebuildTask?.cancel()
        rebuildTask = nil
        cancelFastRebuild()
        frameTask?.cancel()
        frameTask = nil
        cancelSeeks()
        player?.replaceCurrentItem(with: nil)
        editor = nil
        folder = nil
        movie = nil
        takeAsset = nil
        installedRenderScale = 0
        lastObservedPlayhead = -1
        resetAim()
    }

    public func takeChanged() {
        guard let editor else { return }
        if let kept = takeAsset, kept.inputs == editor.take.compositionInputs, player?.currentItem != nil {
            // Look, blur, zoom, shape, caption, and camera-bubble edits update live at ~30 Hz.
            rebuildTask?.cancel()
            rebuildTask = nil
            scheduleFastRebuild()
        } else {
            // Trim, cut, and speed-region edits rebuild the underlying AVMutableComposition.
            cancelFastRebuild()
            rebuildStructural(after: .milliseconds(120))
        }
        renderAim()
    }

    // MARK: PlaybackControlling

    public func togglePlay() {
        isPlaying ? pause() : play(rate: 1)
    }

    public func shuttle(_ rate: Double) {
        rate == 0 ? pause() : play(rate: rate)
    }

    public func pause() {
        player?.pause()
        isPlaying = false
    }

    private func play(rate: Double) {
        guard let player, let editor, let item = player.currentItem else { return }
        if rate < 0, !item.canPlayReverse {
            editor.playhead = max(editor.playhead - 1, editor.take.trim.lowerBound)
            return
        }
        // Clear any pending paused scrub seeks so playback starts cleanly from the current frame.
        cancelSeeks()
        // At the end of the clip (a cut can end it before the trim does), restart cleanly before setting rate.
        if rate > 0, map.output(at: editor.playhead) >= map.duration - 0.05 {
            let start = editor.take.trim.lowerBound
            editor.playhead = start
            lastObservedPlayhead = start
            isPlaying = true
            let gen = seekState.generation
            if let req = seekState.request(to: start, exact: true, force: true) {
                performSeek(on: player, request: req) { [weak self] in
                    guard let self, self.isPlaying, self.seekState.generation == gen else { return }
                    self.player?.rate = Float(rate)
                }
            }
            return
        }
        player.rate = Float(rate)
        isPlaying = true
    }

    // MARK: Player item

    /// Leading + trailing throttled videoComposition swap so dragging blur boxes or sliders updates
    /// live under the pointer without waiting 150 ms after mouse-up.
    private func scheduleFastRebuild() {
        if fastRebuildTask != nil {
            fastRebuildPending = true
            return
        }
        fastRebuildGeneration += 1
        let gen = fastRebuildGeneration
        fastRebuildPending = false
        fastRebuildTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.fastRebuildGeneration == gen {
                if let last = self.lastFastRebuild {
                    let elapsed = last.duration(to: .now)
                    if elapsed < Self.fastRebuildInterval {
                        try? await Task.sleep(for: Self.fastRebuildInterval - elapsed)
                    }
                }
                guard !Task.isCancelled, self.fastRebuildGeneration == gen,
                      let editor = self.editor, let folder = self.folder,
                      let kept = self.takeAsset, kept.inputs == editor.take.compositionInputs,
                      let item = self.player?.currentItem else { break }
                // Clear pending right before capturing state so edits arriving during the throttle
                // sleep are folded into this build instead of triggering a duplicate pass.
                self.fastRebuildPending = false
                let take = editor.take
                let scale = self.currentRenderScale(for: take)
                let composition = await PlayerItemFactory.videoComposition(
                    take: take, folder: folder, asset: kept,
                    shape: take.currentShape, fps: 60,
                    pointer: editor.pointer, renderScale: scale
                )
                guard !Task.isCancelled, self.fastRebuildGeneration == gen,
                      self.player?.currentItem === item else { break }
                item.videoComposition = composition
                self.installedRenderScale = scale
                self.lastFastRebuild = .now
                if !self.isPlaying { self.requestSeek(to: editor.playhead, exact: true, force: true) }
                if !self.fastRebuildPending { break }
            }
            if let self, self.fastRebuildGeneration == gen {
                self.fastRebuildTask = nil
            }
        }
    }

    private func rebuildStructural(after delay: Duration) {
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, let editor, let folder else { return }
            let take = editor.take
            do {
                let built = try await PlayerItemFactory.asset(take: take, folder: folder)
                guard !Task.isCancelled else { return }
                let scale = currentRenderScale(for: editor.take)
                let composition = await PlayerItemFactory.videoComposition(take: take, folder: folder, asset: built,
                                                                           shape: take.currentShape, fps: 60,
                                                                           pointer: editor.pointer, renderScale: scale)
                guard !Task.isCancelled else { return }
                takeAsset = built
                map = built.map
                installedRenderScale = scale
                install(AVPlayerItem(asset: built.asset), videoComposition: composition, take: take)
                if abs(currentRenderScale(for: editor.take) - scale) >= 0.24 {
                    scheduleFastRebuild()
                }
            } catch {
                if let timeObserver { player?.removeTimeObserver(timeObserver) }
                timeObserver = nil
                player = nil
                takeAsset = nil
                installedRenderScale = 0
            }
        }
    }

    private func install(_ item: AVPlayerItem, videoComposition: AVVideoComposition, take: Take) {
        item.videoComposition = videoComposition
        let wasPlaying = isPlaying
        let player = player ?? makePlayer()
        cancelSeeks()
        player.replaceCurrentItem(with: item)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isPlaying = false }
        }
        if let editor { requestSeek(to: editor.playhead, exact: true, force: true) }
        if wasPlaying { player.play() }
    }

    private func makePlayer() -> AVPlayer {
        let player = AVPlayer()
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.seekState.isSeeking, let editor = self.editor else { return }
                let t = self.map.source(at: time.seconds)
                self.seekState.notePlaybackTime(t)
                self.lastObservedPlayhead = t
                editor.playhead = t
            }
        }
        self.player = player
        return player
    }

    /// Coalesced seek: keeps at most one `AVPlayer.seek` in flight so rapid timeline scrubbing never
    /// piles up canceled decodes. Active scrubbing uses fast tolerance, then snaps frame-exact.
    private func requestSeek(to t: Double, exact: Bool, force: Bool = false) {
        guard let player, player.currentItem != nil else { return }
        guard let req = seekState.request(to: t, exact: exact, force: force) else { return }
        performSeek(on: player, request: req)
    }

    private func performSeek(on player: AVPlayer, request: SeekCoalescer.Request, onComplete: (@MainActor () -> Void)? = nil) {
        let time = CMTime(seconds: map.output(at: request.time), preferredTimescale: 600)
        let tolerance: CMTime = request.exact ? .zero : Self.scrubTolerance
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                if let next = self.seekState.complete(generation: request.generation, finished: finished) {
                    if let currentPlayer = self.player, currentPlayer.currentItem != nil {
                        self.performSeek(on: currentPlayer, request: next, onComplete: onComplete)
                    }
                } else {
                    onComplete?()
                }
            }
        }
    }

    private func scheduleScrubSnap(for t: Double) {
        scrubSnapTask?.cancel()
        scrubSnapTask = Task { [weak self] in
            try? await Task.sleep(for: Self.scrubSnapDelay)
            guard !Task.isCancelled, let self, !self.isPlaying else { return }
            self.requestSeek(to: t, exact: true, force: true)
        }
    }

    /// Scrubbing while paused moves the player; while playing the player moves the playhead.
    private func watchPlayhead(_ editor: EditorModel) {
        let id = ObjectIdentifier(editor)
        withObservationTracking {
            _ = editor.playhead
            _ = editor.selectedZoom
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let editor = self.editor, ObjectIdentifier(editor) == id else { return }
                let playheadMoved = abs(editor.playhead - self.lastObservedPlayhead) > 0.0005
                self.lastObservedPlayhead = editor.playhead
                if !self.isPlaying {
                    if playheadMoved {
                        self.requestSeek(to: editor.playhead, exact: false)
                        self.scheduleScrubSnap(for: editor.playhead)
                    }
                    self.refreshFrame()
                } else if abs(editor.playhead - self.seekState.lastSeek) > 0.05 {
                    // A click on the ruler while playing: the player jumps there and plays on.
                    self.requestSeek(to: editor.playhead, exact: true, force: true)
                }
                self.watchPlayhead(editor)
            }
        }
    }

    // MARK: Frames

    private func refreshFrame() {
        guard let editor, editor.selectedZoom != nil, let movie else { return }
        frameTask?.cancel()
        let t = editor.playhead
        let immediate = aimImage == nil
        // The recording never needs more pixels than the canvas it is drawn into.
        let canvas = editor.take.currentShape.pixelSize(recording: editor.take.size)
        let limit = CGSize(width: canvas.width, height: canvas.height)
        frameTask = Task { [weak self] in
            if !immediate { try? await Task.sleep(for: .milliseconds(40)) }
            guard !Task.isCancelled, let image = await Self.frame(of: movie, at: t, maximumSize: limit) else { return }
            guard let self, !Task.isCancelled else { return }
            recordingFrame = image
            frameNumber += 1
            renderAim()
        }
    }

    /// Draws the Aim still off the main actor at the stage's size. Zoom edits (aim, depth) do not
    /// change it, so only a new frame, a look edit or a bigger stage draws again; the old still
    /// stays up until the new one is ready.
    private func renderAim() {
        guard let editor, let recordingFrame, let aimRenderer else { return }
        let take = editor.take
        let canvas = take.currentShape.pixelSize(recording: take.size)
        let backing = NSScreen.main?.backingScaleFactor ?? 2
        let stage = CGSize(width: stagePoints.width * backing, height: stagePoints.height * backing)
        let scale = StillRenderer.previewScale(canvas: CGSize(width: canvas.width, height: canvas.height), stagePixels: stage)
        let key = AimKey(inputs: take.aimInputs, frame: frameNumber, scale: scale)
        // A smaller stage keeps the sharper still it has.
        if let last = aimRequested, last.inputs == key.inputs, last.frame == key.frame, last.scale >= key.scale { return }
        aimRequested = key
        aimRenderer.submit(AimRequest(take: take, folder: folder, recording: recordingFrame, playhead: editor.playhead, scale: scale))
    }

    /// The output at the playhead in every shape, rendered off the main actor. Pass `platePixels`
    /// when only small preview plates are needed (such as the export sheet's 120 pt tiles).
    public func outputStills(platePixels: CGSize? = nil) async -> [ShapePreset: CGImage] {
        guard let editor, let movie, let folder else { return [:] }
        let take = editor.take
        let t = editor.playhead
        let pointer = editor.pointer
        return await Task.detached(priority: .userInitiated) {
            let maxDecode = platePixels.map { CGSize(width: max($0.width * 2, 480), height: max($0.height * 2, 480)) }
            guard let frame = await Self.frame(of: movie, at: t, maximumSize: maxDecode) else { return [:] }
            var cameraFrame: CGImage?
            if let camera = take.camera {
                let camMax = platePixels.map { CGSize(width: max($0.width, 360), height: max($0.height, 360)) }
                cameraFrame = await Self.frame(
                    of: folder.appending(path: camera.file),
                    at: max(t - camera.startOffset, 0),
                    maximumSize: camMax
                )
            }
            var stills: [ShapePreset: CGImage] = [:]
            for shape in ShapePreset.allCases {
                if Task.isCancelled { return [:] }
                let layout = ShapeLayout(shape: shape, recordingSize: take.size, padding: take.look.padding)
                let scale = platePixels.map { StillRenderer.previewScale(canvas: layout.canvas, stagePixels: $0) } ?? 1
                let path = CameraPath(
                    zooms: take.zooms, layout: layout,
                    pointer: pointer.map { p in { @Sendable t in p.position(at: t) } },
                    duration: take.duration
                )
                stills[shape] = StillRenderer.render(
                    take: take, folder: folder, shape: shape, recording: frame, camera: path.camera(at: t),
                    pointer: pointer?.position(at: t).map { ($0, pointer?.shape(at: t) ?? .arrow) },
                    ring: pointer?.ring(at: t).map { ($0.center, $0.progress) },
                    cameraFrame: cameraFrame, at: t, depthProgress: path.depthProgress(at: t), scale: scale
                )
            }
            return stills
        }.value
    }

    /// One recording frame, within a frame of `t`, no bigger than `maximumSize` when given.
    nonisolated private static func frame(of movie: URL, at t: Double, maximumSize: CGSize? = nil) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.appliesPreferredTrackTransform = true
        if let maximumSize { generator.maximumSize = maximumSize }
        let tolerance = CMTime(value: 1, timescale: 60)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        return try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
    }
}
