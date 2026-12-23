import AppKit
import DollyCore
import DollyRender
import DollySystem
import DollyUI
import SwiftUI

/// Record bar, area picker, countdown, menu bar timer and permission window around the
/// RecordingController (spec 4). Owned by the app delegate; never created in shot mode or tests.
@MainActor
final class RecordingWiring {
    private(set) var controller: RecordingController
    var onTake: (Take) -> Void = { _ in }
    /// Zoom names read from the screen, which arrive after the take was handed over.
    var onZoomNames: (UUID, [ZoomNameUpdate]) -> Void = { _, _ in } {
        didSet { forwardZoomNames() }
    }
    /// The Camera and Microphone switches changed; the app remembers them in the settings.
    var onDevices: (RecordBarModel) -> Void = { _ in }
    /// The bar opened, and later closed with a recording started (true) or not (false).
    var onChoosing: () -> Void = {}
    var onChoiceEnded: (Bool) -> Void = { _ in }

    private let paths: DollyPaths
    private var settings: DollyCore.Settings
    private let shortcut: String
    private let areaPicker = AreaPicker()
    private let highlight = WindowHighlight()
    private let cameraPreview = CameraPreview()
    private let previewPanel = CameraPreviewPanel()
    /// The camera the preview has open, so redrawing the bar does not reopen it.
    private var previewing: String?
    private var barPanel: KeyablePanel?
    private var sleepObserver: NSObjectProtocol?
    /// The Advanced switches the current controller was built with.
    private var builtAdvanced: DollyCore.Settings.Advanced
    private var countdownPanel: NSPanel?
    private var permissionWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusHost: NSHostingView<StatusTimerView>?
    private var ticker: Timer?
    private var startedAt = Date()
    private var bar = RecordBarModel()
    private var windows: [PickableWindow] = []
    /// While the bar is open: the window last seen in front, and the timer that checks it.
    private var seenFront: UInt32?
    private var frontWatch: Timer?
    private var refreshingWindows = false
    private var lastTarget: (target: TargetKind, displayID: UInt32, windowID: UInt32?, rect: CGRect, scale: Double)?
    /// The take id of the active recording run; nil during countdown or idle.
    private var activeRunID: UUID?
    private var handledTakeIDs: Set<UUID> = []
    private var suppressDelivery = false
    private var endingRecording = false
    private var failureShownForCurrentRun = false

    init(paths: DollyPaths, settings: DollyCore.Settings) {
        self.paths = paths
        self.settings = settings
        shortcut = settings.hotkey.displayString
        // onZoomNames is set once init is done; its didSet hooks it to this controller.
        controller = Self.makeController(paths: paths, settings: settings)
        builtAdvanced = settings.advanced
        wireController()
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopNow(reason: .sleep) }
        }
    }

    private func forwardZoomNames() {
        controller.onZoomNames = { [weak self] id, updates in self?.onZoomNames(id, updates) }
    }

    private func wireController() {
        forwardZoomNames()
        controller.onRecordingStarted = { [weak self] id in
            guard let self else { return }
            self.activeRunID = id
            self.countdownPanel?.orderOut(nil)
            self.countdownPanel = nil
            self.showStatusTimer()
        }
    }

    private static func makeController(paths: DollyPaths, settings: DollyCore.Settings) -> RecordingController {
        RecordingController(
            store: TakeStore(paths: paths), source: LiveRecordingSource(),
            pointer: PointerSampler(clickSource: settings.advanced.clickSource, pointerShapes: settings.advanced.pointerShapes),
            clock: HostClock(), disk: LiveDiskSpace(), rules: ZoomRules(), namer: ZoomNamer(),
            camera: LiveCameraSource(), microphone: LiveMicrophoneSource()
        )
    }

    /// New Advanced switches take effect at the next recording, never during one.
    func apply(_ settings: DollyCore.Settings) {
        self.settings = settings
        rebuildIfNeeded()
    }

    /// A change made while recording applies once the recording ends.
    private func rebuildIfNeeded() {
        guard settings.advanced != builtAdvanced else { return }
        switch controller.state {
        case .idle, .failed:
            controller = Self.makeController(paths: paths, settings: settings)
            wireController()
            builtAdvanced = settings.advanced
        default: break
        }
    }

    var currentFolder: URL? { controller.recordingFolder }

    var isRecording: Bool {
        switch controller.state {
        case .recording, .finishing: true
        default: false
        }
    }

    /// Quit: finish the take so it is not left without take.json, waiting for a stop that is
    /// already saving.
    func stopForQuit() async {
        if isRecording {
            await controller.stop(hostTime: HostClock().now(), reason: .quit)
        }
        finishTimer()
    }

    private func stopNow(reason: RecordingStopReason) {
        guard case .recording = controller.state else { return }
        Task {
            await controller.stop(hostTime: HostClock().now(), reason: reason)
            finishTimer()
        }
    }

    func hotkeyPressed() {
        switch RecordBarModel.hotkey(in: controller.state) {
        case .openBar: openBar()
        case .stop: Task { await stop() }
        case .cancelCountdown: controller.cancelCountdown()
        case .ignore: break
        }
    }

    /// Opening Dolly with nothing to edit; never stops or cancels a recording that is under way.
    func openBarIfIdle() {
        if RecordBarModel.hotkey(in: controller.state) == .openBar { openBar() }
    }

    private func openBar() {
        guard PermissionProbe.preflight() else { return showPermission(denied: false) }
        onChoosing()
        // Read before the bar shows; the bar never activates Dolly, but the editor might be in front.
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        Task {
            windows = await WindowCatalog.windows()
            bar.prepare(windows: windows, frontmostPID: frontmost)
            bar.load(from: settings)
            // A switch left on whose permission was since taken away starts off.
            if bar.camera, PermissionProbe.camera() != .allowed { bar.camera = false }
            if bar.microphone, PermissionProbe.microphone() != .allowed { bar.microphone = false }
            showBar()
            watchFront()
        }
    }

    /// Clicking another window while the bar is open picks it. A window switch inside one app sends
    /// no notification Dolly may use, so this reads the front window four times a second, only while
    /// the bar is open.
    private func watchFront() {
        seenFront = WindowCatalog.frontWindowID()
        frontWatch?.invalidate()
        frontWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFront() }
        }
    }

    private func checkFront() {
        guard barPanel != nil, let front = WindowCatalog.frontWindowID(), front != seenFront else { return }
        seenFront = front
        if bar.follow(frontWindow: front, in: windows) { return showBar() }
        guard !windows.contains(where: { $0.id == front }), !refreshingWindows else { return }
        // A window the bar has not listed yet, such as one just opened.
        refreshingWindows = true
        Task {
            let fresh = await WindowCatalog.windows()
            refreshingWindows = false
            guard barPanel != nil else { return }
            windows = fresh
            _ = bar.follow(frontWindow: front, in: windows)
            showBar()
        }
    }

    // MARK: Record bar

    private func showBar() {
        barPanel?.orderOut(nil)
        highlight.show(bar.target == .window ? windows.first { $0.id == bar.windowID }?.frame : nil)
        let binding = Binding(get: { self.bar }, set: { next in
            let devicesChanged = next.cameraID != self.bar.cameraID || next.microphoneID != self.bar.microphoneID
                || next.systemAudio != self.bar.systemAudio
            self.bar = next
            if devicesChanged { self.onDevices(next) }
            self.showBar()
        })
        var devices = RecordBarDevices()
        devices.cameras = CaptureDevices.cameras().map { DeviceOption(id: $0.id, name: $0.name) }
        devices.microphones = CaptureDevices.microphones().map { DeviceOption(id: $0.id, name: $0.name) }
        devices.toggleCamera = { [weak self] in self?.toggle(camera: true) }
        devices.toggleMicrophone = { [weak self] in self?.toggle(camera: false) }
        let view = RecordBar(model: binding, windows: windows, shortcut: shortcut, devices: devices,
                             record: { [weak self] in self?.record() }, cancel: { [weak self] in self?.cancelBar() })
        let host = NSHostingView(rootView: view.focusEffectDisabled())
        let size = host.fittingSize
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let panel = barPanel ?? KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.setFrame(CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 24, width: size.width, height: size.height), display: true)
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.makeKeyAndOrderFront(nil)
        barPanel = panel
        updatePreview()
    }

    /// The preview shows while the Camera switch is on and the bar is open; nothing opens the
    /// camera otherwise.
    private func updatePreview() {
        guard let barPanel, bar.camera, PermissionProbe.camera() == .allowed else {
            previewPanel.hide()
            cameraPreview.stop()
            previewing = nil
            return
        }
        let device = bar.cameraID ?? ""
        if previewing != device {
            guard let view = cameraPreview.start(deviceID: device) else { return previewPanel.hide() }
            previewing = device
            previewPanel.show(view, below: barPanel.frame)
        }
    }

    /// A switch turns on only once macOS allows the device; the first time, Dolly says why first.
    private func toggle(camera: Bool) {
        if camera ? bar.camera : bar.microphone {
            if camera { bar.camera = false } else { bar.microphone = false }
            onDevices(bar)
            return showBar()
        }
        var wanted = bar
        if camera { wanted.camera = true } else { wanted.microphone = true }
        switch wanted.permissionStep(camera: PermissionProbe.camera(), microphone: PermissionProbe.microphone()) {
        case .askCamera, .askMicrophone: showDevicePermission(camera: camera, denied: false)
        case .cameraDenied, .microphoneDenied: showDevicePermission(camera: camera, denied: true)
        case nil:
            bar = wanted
            onDevices(bar)
            showBar()
        }
    }

    private func showDevicePermission(camera: Bool, denied: Bool) {
        let copy = camera ? PermissionWindowModel.camera : PermissionWindowModel.microphone
        let settingsURL = camera ? PermissionProbe.cameraSettingsURL : PermissionProbe.microphoneSettingsURL
        let view = PermissionWindowView(copy: copy, denied: denied, allow: { [weak self] in
            Task { @MainActor in
                let granted = camera ? await PermissionProbe.requestCamera() : await PermissionProbe.requestMicrophone()
                guard let self else { return }
                if granted {
                    self.permissionWindow?.close()
                    if camera { self.bar.camera = true } else { self.bar.microphone = true }
                    self.onDevices(self.bar)
                    if self.barPanel != nil { self.showBar() }
                } else {
                    self.showDevicePermission(camera: camera, denied: true)
                }
            }
        }, openSettings: {
            if let settingsURL { NSWorkspace.shared.open(settingsURL) }
        })
        present(view, title: copy.title)
    }

    private func closeBar() {
        frontWatch?.invalidate()
        frontWatch = nil
        seenFront = nil
        previewPanel.hide()
        cameraPreview.stop()
        previewing = nil
        highlight.hide()
        barPanel?.orderOut(nil)
        barPanel = nil
    }

    private func cancelBar() {
        closeBar()
        onChoiceEnded(false)
    }

    private func record() {
        closeBar()
        switch bar.target {
        case .display:
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            guard let screen else { return onChoiceEnded(false) }
            begin(target: .display, displayID: screen.displayID, windowID: nil, rect: screen.frame, scale: screen.backingScaleFactor)
        case .window:
            guard let window = windows.first(where: { $0.id == bar.windowID }) else { return onChoiceEnded(false) }
            let scale = NSScreen.screens.first { $0.displayID == window.displayID }?.backingScaleFactor ?? 2
            begin(target: .window, displayID: window.displayID, windowID: window.id, rect: window.frame, scale: scale)
        case .area:
            areaPicker.pick { [weak self] rect, screen in
                guard let self else { return }
                guard let rect, let screen else { return onChoiceEnded(false) }
                begin(target: .area, displayID: screen.displayID, windowID: nil, rect: rect, scale: screen.backingScaleFactor)
            }
        case .imported:
            onChoiceEnded(false)
        }
    }

    private func begin(target: TargetKind, displayID: UInt32, windowID: UInt32?, rect: CGRect, scale: Double) {
        // The bar can stay open while a recording starts from the hotkey.
        switch controller.state {
        case .idle, .failed: break
        default: return
        }
        guard var plan = try? RecordingPlan.make(target: target, displayID: displayID, windowID: windowID, globalRect: rect, scale: scale) else {
            NSSound.beep()
            return onChoiceEnded(false)
        }
        lastTarget = (target, displayID, windowID, rect, scale)
        activeRunID = nil
        failureShownForCurrentRun = false
        bar.apply(to: &plan)
        plan.nameHint = TakeName.suggestion(target: target, rect: rect, windowID: windowID, windows: windows)
        showCountdown(over: rect)
        Task {
            await controller.start(plan: plan)
            countdownPanel?.orderOut(nil)
            countdownPanel = nil
            switch controller.state {
            case .recording:
                showStatusTimer()
            case .finishing:
                // Stopped while camera or microphone were opening; stop() or finishTimer() will deliver the take.
                break
            case .idle:
                if let runID = activeRunID, let take = controller.lastTake, take.id == runID, !suppressDelivery {
                    clearTimer()
                    deliverIfNeeded(take)
                } else if activeRunID == nil, !suppressDelivery {
                    // Countdown was cancelled before recording started: bring back the stepped-aside editor.
                    onChoiceEnded(false)
                }
            case .failed(let message):
                activeRunID = nil
                clearTimer()
                onChoiceEnded(false)
                reportFailureOnce(message)
            case .countdown:
                break
            }
        }
    }

    // MARK: Countdown and timer

    private func showCountdown(over rect: CGRect) {
        let panel = NSPanel(contentRect: CGRect(x: rect.midX - 60, y: rect.midY - 60, width: 120, height: 120),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: CountdownHost(controller: controller))
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        countdownPanel = panel
    }

    private func showStatusTimer() {
        guard statusItem == nil else { return }
        startedAt = Date()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let host = NSHostingView(rootView: StatusTimerView(elapsed: 0))
        host.frame = CGRect(origin: CGPoint(x: 2, y: 2), size: host.fittingSize)
        item.button?.addSubview(host)
        item.button?.frame.size.width = host.fittingSize.width + 4
        item.length = host.fittingSize.width + 4
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = RecordBarModel.tooltip(elapsed: 0, shortcut: shortcut) + " Right-click for more."
        statusItem = item
        statusHost = host
        var seconds = 0
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard !self.endingRecording else { return }
                seconds += 1
                let elapsed = Date().timeIntervalSince(self.startedAt)
                self.statusHost?.rootView = StatusTimerView(elapsed: elapsed)
                self.statusItem?.button?.toolTip = RecordBarModel.tooltip(elapsed: elapsed, shortcut: self.shortcut) + " Right-click for more."
                // A stream that stopped on its own shows within a second; disk and length every 5 s.
                let checkDisk = seconds % 5 == 0
                Task {
                    if checkDisk { await self.controller.tick(hostTime: HostClock().now()) }
                    switch self.controller.state {
                    case .recording, .finishing: break
                    default: self.finishTimer()
                    }
                }
            }
        }
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isContext = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        if isContext, let button = statusItem?.button {
            let menu = NSMenu()
            menu.autoenablesItems = false
            let stopItem = NSMenuItem(title: "Stop Recording", action: #selector(stopClicked), keyEquivalent: "")
            stopItem.target = self
            stopItem.isEnabled = !endingRecording
            menu.addItem(stopItem)
            menu.addItem(.separator())
            let restartItem = NSMenuItem(title: "Start Over (Moves This Take to the Trash)", action: #selector(restartClicked), keyEquivalent: "")
            restartItem.target = self
            restartItem.isEnabled = lastTarget != nil && !endingRecording
            menu.addItem(restartItem)
            let discardItem = NSMenuItem(title: "Move Recording to Trash", action: #selector(discardClicked), keyEquivalent: "")
            discardItem.target = self
            discardItem.isEnabled = !endingRecording
            menu.addItem(discardItem)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
            return
        }
        Task { await stop() }
    }

    @objc private func stopClicked() { Task { await stop() } }
    @objc private func restartClicked() { Task { await discardRecording(restart: true) } }
    @objc private func discardClicked() { Task { await discardRecording(restart: false) } }

    private func deliverIfNeeded(_ take: Take) {
        guard !suppressDelivery, activeRunID == take.id else { return }
        guard handledTakeIDs.insert(take.id).inserted else { return }
        if handledTakeIDs.count > 64 { handledTakeIDs = [take.id] }
        activeRunID = nil
        onChoiceEnded(true)
        onTake(take)
    }

    private func reportFailureOnce(_ message: String) {
        guard !failureShownForCurrentRun else { return }
        failureShownForCurrentRun = true
        if message == RecordingController.couldNotStartMessage, !PermissionProbe.preflight() {
            showPermission(denied: true)
        } else {
            showFailure(message)
        }
    }

    private func stop() async {
        guard !endingRecording else { return }
        endingRecording = true
        statusHost?.rootView = StatusTimerView(elapsed: 0, saving: true)
        defer { endingRecording = false }
        let runID = activeRunID
        let take = await controller.requestStop(hostTime: HostClock().now())
        let state = controller.state
        let resolvedTake: Take? = take ?? (runID.flatMap { id in
            controller.lastTake?.id == id ? controller.lastTake : nil
        })
        clearTimer()
        if let resolvedTake {
            deliverIfNeeded(resolvedTake)
        } else if case .failed(let message) = state {
            activeRunID = nil
            onChoiceEnded(false)
            reportFailureOnce(message)
        }
    }

    private func discardRecording(restart: Bool) async {
        guard !endingRecording else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        if elapsed > 10 {
            let confirm = NSAlert()
            confirm.messageText = restart ? "Start this recording over?" : "Move this recording to the Trash?"
            confirm.informativeText = "The \(RecordBarModel.timerText(elapsed: elapsed)) recorded so far will be moved to the Trash."
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: restart ? "Start Over" : "Move to Trash")
            NSApp.activate()
            guard confirm.runModal() == .alertSecondButtonReturn else { return }
        }
        endingRecording = true
        statusHost?.rootView = StatusTimerView(elapsed: 0, saving: true)
        suppressDelivery = true
        let runID = activeRunID
        let folder = controller.recordingFolder
        let target = lastTarget
        defer {
            suppressDelivery = false
            endingRecording = false
        }
        let take = await controller.requestStop(hostTime: HostClock().now())
        let discardedID = take?.id ?? runID
        if let discardedID { handledTakeIDs.insert(discardedID) }
        activeRunID = nil
        clearTimer()
        let store = TakeStore(paths: paths)
        let folderToTrash = discardedID.map { store.folder(for: $0) } ?? folder
        if let folderToTrash, FileManager.default.fileExists(atPath: folderToTrash.path(percentEncoded: false)) {
            do {
                try store.moveToTrash(folderToTrash)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not move the recording to the Trash"
                alert.informativeText = "The recording is still in ~/Movies/Dolly/Takes."
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Show in Finder")
                NSApp.activate()
                if alert.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([folderToTrash])
                }
            }
        }
        if restart, let target {
            begin(target: target.target, displayID: target.displayID, windowID: target.windowID,
                  rect: target.rect, scale: target.scale)
        } else {
            onChoiceEnded(false)
        }
    }

    /// The recording ended without the owner's stop (window closed, disk, length, sleep, an error):
    /// open the take it saved, or say why there is none.
    private func finishTimer() {
        guard !suppressDelivery else { return clearTimer() }
        let state = controller.state
        let candidate = controller.lastTake
        clearTimer()
        switch state {
        case .failed(let message):
            activeRunID = nil
            onChoiceEnded(false)
            reportFailureOnce(message)
        default:
            if let candidate { deliverIfNeeded(candidate) }
        }
    }

    private func clearTimer() {
        ticker?.invalidate()
        ticker = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        statusHost = nil
        rebuildIfNeeded()
    }

    private func showFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = message == RecordingController.noDiskMessage
            ? "Dolly needs 2 GB free to start a recording."
            : "If a take was started, its folder in ~/Movies/Dolly/Takes keeps what was recorded."
        alert.addButton(withTitle: "OK")
        let hasTakes = message != RecordingController.noDiskMessage
            && FileManager.default.fileExists(atPath: paths.takesFolder.path(percentEncoded: false))
        if hasTakes { alert.addButton(withTitle: "Show in Finder") }
        NSApp.activate()
        if hasTakes, alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(paths.takesFolder)
        } else if !hasTakes {
            alert.runModal()
        }
    }

    // MARK: Permission

    private func showPermission(denied: Bool) {
        let view = PermissionWindowView(denied: denied, allow: { PermissionProbe.requestOnce() }, openSettings: {
            if let url = PermissionProbe.screenRecordingSettingsURL { NSWorkspace.shared.open(url) }
        })
        present(view, title: PermissionWindowModel.title)
    }

    private func present(_ view: PermissionWindowView, title: String) {
        let window = permissionWindow ?? NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.contentView = NSHostingView(rootView: view.focusEffectDisabled())
        window.setContentSize(window.contentView?.fittingSize ?? CGSize(width: 440, height: 200))
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        permissionWindow = window
    }
}

/// Shows the controller's countdown number while it counts.
private struct CountdownHost: View {
    let controller: RecordingController
    var body: some View {
        if case .countdown(let n) = controller.state { CountdownView(number: n) } else { Color.clear }
    }
}
