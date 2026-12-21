// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
@preconcurrency import ApplicationServices
import WobblyCore

@MainActor
final class DragSession {
    enum Phase {
        /// The mouse is holding the window.
        case dragging
        /// Released (or effect in progress): the jelly settles at `origin`.
        case settling
        /// Real window being moved back into place; waiting for the app to apply it.
        case restoring(deadline: CFTimeInterval)
        /// The real window is visible again: fading out the overlay's shadow, then removing the overlay.
        case closing(ticksLeft: Int)
        /// Can't animate (full screen, no AX…): just swallow the rest of the gesture.
        case aborted
    }

    let window: WindowInfo
    var phase = Phase.dragging
    var mouseDown = true
    var axResolved = false
    var axWindow: AXUIElement?
    var grabLocal: CGPoint
    var cursor: CGPoint
    /// Top-left corner of the rigid frame (where the window would be without deformation).
    var origin: CGPoint
    // Advance the spring immediately, even when the first texture is still in flight.
    var pendingModel: WobblyModel?
    var lastMotionTime: CFTimeInterval?
    var releaseTimeout: Task<Void, Never>?
    var deformer: WindowDeformer?
    var framePresented = false
    var hidden = false
    var parkedFrame: CGRect?
    var needsActivationCapture = false
    var validatedAnchor: CGPoint?
    var releasedAt: CFTimeInterval = 0
    var firstMotion: CFTimeInterval?
    var drawShadow = true
    /// The overlay draws the shadow: only while the real window, with its native one, is parked.
    var overlayShadow = false
    /// Mouse-less effects (maximize, resize): they create their deformer once the capture arrives.
    var makeEffect: ((CGSize) -> WindowDeformer)?
    var tiles: (x: Int, y: Int)?
    /// Shadow of the capture on screen: the native one, which depends on whether the window was active.
    var startLive: Task<Void, Never>?
    var live: LiveCapture?
    var shadow: ShadowInsets?

    init(window: WindowInfo, cursor: CGPoint) {
        self.window = window
        self.cursor = cursor
        origin = window.frame.origin
        grabLocal = CGPoint(x: cursor.x - origin.x, y: cursor.y - origin.y)
    }

    func trackMotion(to point: CGPoint, at time: CFTimeInterval) {
        let newOrigin = CGPoint(x: point.x - grabLocal.x, y: point.y - grabLocal.y)
        if let pendingModel, let previous = lastMotionTime {
            pendingModel.step(Float(max(0, time - previous)))
        }
        lastMotionTime = time
        cursor = point
        origin = newOrigin
        (model ?? pendingModel)?.moveGrab(to: SIMD2(point), origin: SIMD2(origin))
    }

    func takeModel(at time: CFTimeInterval) -> WobblyModel? {
        guard let model = pendingModel, mouseDown || time - releasedAt <= Self.flickGrace else { return nil }
        pendingModel = nil
        releaseTimeout?.cancel()
        releaseTimeout = nil
        return model
    }

    static let flickGrace: TimeInterval = 0.12

    var model: WobblyModel? { makeEffect == nil ? deformer as? WobblyModel : nil }

    var isAborted: Bool {
        if case .aborted = phase { return true }
        return false
    }
}

/// The trick: when a window is grabbed it is captured with ScreenCaptureKit, drawn deformed in an overlay,
/// and the real window is parked off-screen via Accessibility. Once settled, it moves to its final place.
@MainActor
final class WobblyController: NSObject {
    /// Tags the clicks we replay ourselves so the tap lets them through.
    private static let replayMarker: Int64 = 0x574F_4242
    /// Window edge strip macOS uses for resizing: clicks there are never hijacked.
    private static let resizeBorder: CGFloat = 5

    /// Title bar click held back until we know whether it's a drag or a plain click.
    private struct PendingClick {
        let window: WindowInfo
        let point: CGPoint
        let axWindow: AXUIElement
        let downEvent: CGEvent
        var regrab: DragSession? = nil
    }

    /// Window under a click we let through, in case it turns out to be a resize.
    private struct ResizeWatch {
        let window: WindowInfo
        let point: CGPoint
    }

    private let settings: Settings
    private let renderer: MeshRenderer
    private let capture = WindowCapture()
    private let mover = CoalescingMover()
    private let windowObserver = WindowObserver()
    private var overlays: [OverlayWindow] = []
    private var session: DragSession?
    private var pendingClick: PendingClick?
    private var hoverPoint: CGPoint?
    private var hoverTimer: DispatchSourceTimer?
    private var probe: AXBridge.TitleProbe?
    private var recovery: [CGWindowID: Task<Void, Never>] = [:]
    private var drainDrag = false
    private var pendingInputMS: Double?
    private(set) var lastInputMS: Double?
    private(set) var lastFrameMS: Double?
    private var lastMeasuredMotion: CFTimeInterval = 0
    private var resizeWatch: ResizeWatch?
    private var displayLink: CADisplayLink?
    private weak var linkScreen: NSScreen?
    /// Polls the real window while it is being parked or put back (see `watchRealWindow`).
    private var watcher: DispatchSourceTimer?
    private var lastTick: CFTimeInterval = 0
    private var precapture: (windowID: CGWindowID, startedAt: CFTimeInterval, task: Task<CapturedFrame?, Never>)?
    private var pendingZoom: (element: AXUIElement, pid: pid_t)?
    private var zoomTimer: Timer?
    private var maximizedWindows: Set<CGWindowID> = []

    init?(settings: Settings) {
        guard let renderer = MeshRenderer() else { return nil }
        self.settings = settings
        self.renderer = renderer
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(suspendEffects), name: name, object: nil)
        }
        windowObserver.onMove = { [weak self] element, pid in self?.windowMoved(element, pid: pid) }
        windowObserver.onResize = { [weak self] element, pid in self?.windowResized(element, pid: pid) }
        windowObserver.onWindowCreated = { [weak self] in self?.refreshCaptureContent() }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(refreshCaptureContent), name: name, object: nil)
        }
    }

    func warmUp() {
        Task { await capture.warmUp() }
        windowObserver.start()
        prepareOverlays()
    }

    /// Keeps the capture's window list current so a drag never has to wait for it. Skipped mid-gesture:
    /// raising the grabbed window activates its app, and the refresh would compete with that capture.
    @objc private func refreshCaptureContent() {
        invalidateProbe()
        guard session == nil, pendingClick == nil else { return }
        Task { await capture.refreshContent() }
    }

    // Debounce movement. A continuous sweep should do no window enumeration or AX work.
    private func prepareTitleHit(_ point: CGPoint) {
        guard session == nil, pendingClick == nil else { return }
        hoverPoint = point
        if hoverTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                guard let self, let point = self.hoverPoint, self.session == nil, self.pendingClick == nil,
                      self.settings.enabled, self.settings.titleBarDrag,
                      let info = WindowLocator.window(at: point),
                      point.y - info.frame.minY <= 120 else { return }
                self.probe = AXBridge.TitleProbe(info, at: point)
            }
            timer.resume()
            hoverTimer = timer
        }
        hoverTimer?.schedule(deadline: .now() + .milliseconds(20), leeway: .milliseconds(4))
    }

    private func invalidateProbe() {
        hoverPoint = nil
        probe = nil
    }

    /// Returns true if the event should be swallowed.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker { return false }
        switch type {
        case .mouseMoved:
            prepareTitleHit(event.location)
            return false
        case .leftMouseDown:
            defer { invalidateProbe() }
            drainDrag = false
            let start = CACurrentMediaTime()
            let windows = WindowList()
            let consumed = mouseDown(event, windows: windows)
            if consumed { pendingInputMS = (CACurrentMediaTime() - start) * 1000 }
            resizeWatch = consumed ? nil : watchForResize(at: event.location, windows: windows)
            return consumed
        case .leftMouseDragged:
            if drainDrag { return true }
            return mouseDragged(to: event.location, time: Double(event.timestamp) * 1e-9)
        case .leftMouseUp:
            if drainDrag {
                drainDrag = false
                return true
            }
            let consumed = mouseUp(event)
            if !consumed { checkForResize(endingAt: event.location) }
            return consumed
        case .flagsChanged:
            flagsChanged(event.flags)
            return false
        case .keyDown:
            if (session != nil || pendingClick != nil),
               WindowHandoff.isLayoutCommand(event.flags, keyCode: event.getIntegerValueField(.keyboardEventKeycode)) {
                drainDrag = session?.mouseDown == true || pendingClick != nil
                cancelAll()
            }
            return false
        default:
            return false
        }
    }

    /// Ends any running animation and leaves the real window where it belongs.
    func cancelAll() {
        invalidateProbe()
        zoomTimer?.invalidate()
        pendingZoom = nil
        precapture?.task.cancel()
        precapture = nil
        pendingClick = nil
        resizeWatch = nil
        if let session { finishImmediately(session) }
    }

    // MARK: - Mouse

    private func mouseDown(_ event: CGEvent, windows: WindowList) -> Bool {
        guard settings.enabled else { return false }
        let point = event.location
        let usesModifier = settings.modifier.matches(event.flags)
        let plainClick = WindowHandoff.permitsTitleDrag(event.flags)
        guard usesModifier || (settings.titleBarDrag && plainClick) else { return false }

        if let current = session {
            let frame = CGRect(origin: current.origin, size: current.window.frame.size)
            // Wait for motion before reusing a validated grip. Plain clicks still replay.
            if plainClick, case .settling = current.phase, current.model != nil,
               let ax = current.axWindow, frame.contains(point),
               WindowHandoff.canRegrab(anchor: current.validatedAnchor,
                   local: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY),
                   elapsed: CACurrentMediaTime() - current.releasedAt),
               NSWorkspace.shared.frontmostApplication?.processIdentifier == current.window.pid,
               let down = event.copy() {
                let info = WindowInfo(id: current.window.id, pid: current.window.pid, frame: frame)
                pendingClick = PendingClick(window: info, point: point, axWindow: ax, downEvent: down, regrab: current)
                return true
            }
            if usesModifier, case .settling = current.phase, let model = current.model {
                if frame.contains(point) {
                    current.firstMotion = nil
                    current.validatedAnchor = nil
                    current.phase = .dragging
                    current.mouseDown = true
                    current.cursor = point
                    current.grabLocal = CGPoint(x: point.x - current.origin.x, y: point.y - current.origin.y)
                    model.grab(at: SIMD2(point))
                    return true
                }
            }
            // The real window is parked: if the click lands where it appears, put it back now so it gets the click.
            if frame.contains(point) { finishImmediately(current) }
        }

        guard let info = WindowLocator.mouseTarget(event, in: windows) else { return false }
        if usesModifier {
            beginSession(info, at: point)
            return true
        }

        // Without the shortcut: only the draggable area of the title bar, away from the resize edges.
        // The click is held back until we see whether the mouse moves; if it doesn't, it is replayed untouched.
        let local = CGPoint(x: point.x - info.frame.minX, y: point.y - info.frame.minY)
        guard local.y >= Self.resizeBorder, local.y <= 120,
              local.x >= Self.resizeBorder, info.frame.width - local.x >= Self.resizeBorder else { return false }
        guard let axWindow = AXBridge.titleBarCandidate(info, at: point, probe: probe),
              let downEvent = event.copy() else { return false }
        prefetch(info)
        pendingClick = PendingClick(window: info, point: point, axWindow: axWindow, downEvent: downEvent)
        return true
    }

    private func mouseDragged(to point: CGPoint, time: CFTimeInterval) -> Bool {
        if let pending = pendingClick {
            guard hypot(point.x - pending.point.x, point.y - pending.point.y) >= 2 else { return true }
            pendingClick = nil
            if let current = pending.regrab, current === session, case .settling = current.phase,
               let model = current.model {
                current.phase = .dragging
                current.firstMotion = nil
                current.mouseDown = true
                current.grabLocal = CGPoint(x: pending.point.x - current.origin.x, y: pending.point.y - current.origin.y)
                model.grab(at: SIMD2(pending.point))
            } else {
                beginSession(pending.window, at: pending.point, candidate: pending.axWindow)
            }
        }

        guard let session, session.mouseDown else { return false }
        if session.firstMotion == nil {
            lastInputMS = pendingInputMS
            session.firstMotion = time
            lastFrameMS = nil
            if session.deformer != nil { measurePresentation(session) }
        }
        guard !session.isAborted else { return true }
        session.trackMotion(to: point, at: time)
        if session.model == nil, let axWindow = session.axWindow {
            // No capture yet: move the real window rigidly.
            mover.move(axWindow, to: session.origin)
        }
        return true
    }

    private func mouseUp(_ event: CGEvent) -> Bool {
        if let pending = pendingClick {
            pendingClick = nil
            if let current = pending.regrab, current === session { finishImmediately(current) }
            precapture?.task.cancel()
            precapture = nil
            replayClick(down: pending.downEvent, up: event)
            return true
        }

        guard let session, session.mouseDown else { return false }
        let point = event.location
        session.mouseDown = false
        session.releasedAt = CACurrentMediaTime()
        session.startLive?.cancel()
        if session.isAborted {
            self.session = nil
            return true
        }

        session.trackMotion(to: point, at: Double(event.timestamp) * 1e-9)
        session.origin = finalOrigin(for: session, cursor: point)
        session.phase = .settling
        if session.live?.hasDeliveredFrame == false { session.live = nil }
        if let model = session.model {
            model.release(origin: SIMD2(session.origin))
        } else {
            if let axWindow = session.axWindow { mover.move(axWindow, to: session.origin) }
            session.pendingModel?.release(origin: SIMD2(session.origin))
            if session.pendingModel != nil, session.firstMotion != nil {
                // Commit the drop now. Let only this drag's in-flight capture finish the wobble.
                session.releaseTimeout = Task { [weak self, weak session] in
                    do { try await Task.sleep(for: .seconds(DragSession.flickGrace)) } catch { return }
                    guard let self, let session, self.session === session, session.deformer == nil else { return }
                    session.pendingModel = nil
                    if session.axResolved { self.tearDown() }
                }
            } else if session.axResolved { tearDown() }
        }
        // If AX hasn't answered yet, `axResolved` will place the window when it does.
        return true
    }

    /// Replays mouse down and up in order; the original `clickState` preserves double clicks.
    private func replayClick(down: CGEvent, up: CGEvent) {
        guard let up = up.copy() else { return }
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
            event.post(tap: .cgSessionEventTap)
        }
    }

    private func flagsChanged(_ flags: CGEventFlags) {
        guard settings.enabled, session == nil, pendingClick == nil, settings.modifier.matches(flags),
              let cursor = CGEvent(source: nil)?.location,
              let info = WindowLocator.window(at: cursor) else { return }
        // Capture as soon as the modifier is pressed so the texture is ready by the time the user clicks.
        prefetch(info)
    }

    private func prefetch(_ info: WindowInfo) {
        if let precapture, precapture.windowID == info.id, CACurrentMediaTime() - precapture.startedAt < 1 { return }
        precapture?.task.cancel()
        let task = Task(priority: .userInitiated) { try? await capture.capture(info, shadow: settings.shadow) }
        let started = CACurrentMediaTime()
        precapture = (info.id, started, task)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.precapture?.startedAt == started { self?.precapture = nil }
        }
    }

    private func beginSession(_ info: WindowInfo, at point: CGPoint, candidate: AXUIElement? = nil) {
        if let previous = self.session { finishImmediately(previous, wait: false) }
        let session = DragSession(window: info, cursor: point)
        recovery.removeValue(forKey: info.id)?.cancel()
        self.session = session
        let spring = WobblyModel(size: SIMD2(Float(info.frame.width), Float(info.frame.height)),
                                 origin: SIMD2(info.frame.origin), settings: settings.physics)
        spring.grab(at: SIMD2(point))
        session.pendingModel = spring
        session.needsActivationCapture = NSWorkspace.shared.frontmostApplication?.processIdentifier != info.pid
        if let candidate {
            // The title-bar hit already checked the ID and fullscreen state. Make the
            // very first mouseDragged eligible for a real move before capture returns.
            session.validatedAnchor = session.grabLocal
            session.axWindow = candidate
            session.axResolved = true
            // For an already active app, enqueue the first move before raising.
            if session.needsActivationCapture {
                AXBridge.queue(for: info.pid).async { AXBridge.raise(candidate, pid: info.pid) }
            } else {
                let pid = info.pid
                Task { [weak self, weak session] in
                    guard let self, let session, self.session === session else { return }
                    AXBridge.queue(for: pid).async { AXBridge.raise(candidate, pid: pid) }
                }
            }
            if session.needsActivationCapture { recaptureAfterRaise(session) }
        } else {
            resolveAXWindow(for: session, hitPoint: point)
        }

        guard let precapture, precapture.windowID == info.id, CACurrentMediaTime() - precapture.startedAt < 3 else {
            startCapture(for: session)
            return
        }
        self.precapture = nil
        let task = precapture.task
        Task {
            let cached = await task.value
            guard self.session === session, session.pendingModel != nil else { return }
            if let frame = cached, frame.pointSize == info.frame.size {
                attach(frame, to: session)
            } else {
                startCapture(for: session)
            }
        }
    }

    private func finalOrigin(for session: DragSession, cursor: CGPoint) -> CGPoint {
        var origin = CGPoint(x: (cursor.x - session.grabLocal.x).rounded(), y: (cursor.y - session.grabLocal.y).rounded())
        // macOS won't let the title bar end up under the menu bar; mirror that to avoid a jump at the end.
        if let screen = NSScreen.containing(cgPoint: cursor) {
            origin.y = max(origin.y, screen.cgFrame.minY + screen.menuBarHeight)
        }
        return WindowHandoff.safeOrigin(CGRect(origin: origin, size: session.window.frame.size),
                                        cursor: cursor, screens: NSScreen.screens.map(\.cgVisibleFrame))
    }

    // MARK: - Maximize and resize effects

    private func watchForResize(at point: CGPoint, windows: WindowList) -> ResizeWatch? {
        guard settings.enabled, settings.resizeEffect, session == nil,
              let info = WindowLocator.window(near: point, margin: 8, in: windows) else { return nil }
        return ResizeWatch(window: info, point: point)
    }

    private func checkForResize(endingAt point: CGPoint) {
        guard let watch = resizeWatch else { return }
        resizeWatch = nil
        // The app may apply the final size a moment after the mouse is released.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.playResizeBounce(watch, endPoint: point) }
        }
    }

    private func playResizeBounce(_ watch: ResizeWatch, endPoint: CGPoint) {
        let old = watch.window.frame
        guard settings.resizeEffect, session == nil, let new = WindowLocator.frame(of: watch.window.id),
              abs(new.width - old.width) > 1 || abs(new.height - old.height) > 1,
              let edges = ResizeEdges.between(
                (Float(old.minX), Float(old.minY), Float(old.maxX), Float(old.maxY)),
                (Float(new.minX), Float(new.minY), Float(new.maxX), Float(new.maxY))) else { return }

        let info = WindowInfo(id: watch.window.id, pid: watch.window.pid, frame: new)
        let pickup = SIMD2<Float>(Float(watch.point.x - old.minX), Float(watch.point.y - old.minY))
        let travel = SIMD2<Float>(Float(endPoint.x - watch.point.x), Float(endPoint.y - watch.point.y))
        let physics = settings.physics
        AXBridge.queue(for: info.pid).async { [weak self] in
            guard let axWindow = AXBridge.findWindow(info, hitPoint: endPoint) else { return }
            Task { @MainActor in
                // GNOME uses 20×20 tiles for this effect.
                self?.startEffect(info, axWindow: axWindow, tiles: (20, 20)) { size in
                    ResizeBounce(size: SIMD2(Float(size.width), Float(size.height)), origin: SIMD2(info.frame.origin),
                                 edges: edges, pickup: pickup, pointerTravel: travel, settings: physics)
                }
            }
        }
    }

    // An external move owns the new position. Restoring to session.origin here would undo it.
    private func windowMoved(_ element: AXUIElement, pid: pid_t) {
        invalidateProbe()
        guard let session, session.window.pid == pid, let ax = session.axWindow, CFEqual(element, ax),
              let parked = session.parkedFrame else { return }
        switch session.phase {
        case .dragging, .settling: break
        default: return
        }
        guard WindowHandoff.externalMove(from: parked, to: WindowLocator.frame(of: session.window.id),
                                         screens: NSScreen.screens.map(\.cgVisibleFrame)) else { return }
        drainDrag = session.mouseDown || pendingClick?.regrab === session
        if pendingClick?.regrab === session { pendingClick = nil }
        tearDown()
    }

    /// Called by the AX observer when a window of the active app changes size. With no mouse button
    /// pressed it's a programmatic change (zoom, Fill, Rectangle…); wait for the animation to finish.
    private func windowResized(_ element: AXUIElement, pid: pid_t) {
        invalidateProbe()
        guard settings.enabled, settings.maximizeEffect, NSEvent.pressedMouseButtons == 0 else { return }
        pendingZoom = (element, pid)
        zoomTimer?.invalidate()
        zoomTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkZoom() }
        }
    }

    private func checkZoom() {
        guard let (element, pid) = pendingZoom else { return }
        pendingZoom = nil
        AXBridge.queue(for: pid).async { [weak self] in
            guard let frame = AXBridge.frame(of: element) else { return }
            Task { @MainActor in self?.playZoomEffect(element, pid: pid, frame: frame) }
        }
    }

    private func playZoomEffect(_ element: AXUIElement, pid: pid_t, frame: CGRect) {
        guard settings.maximizeEffect, session == nil,
              let info = WindowLocator.window(pid: pid, frame: frame),
              let screen = NSScreen.containing(cgPoint: CGPoint(x: frame.midX, y: frame.midY)) else { return }

        let visible = screen.cgVisibleFrame
        let tolerance: CGFloat = 16
        let maximized = abs(frame.minX - visible.minX) <= tolerance && abs(frame.minY - visible.minY) <= tolerance
            && abs(frame.maxX - visible.maxX) <= tolerance && abs(frame.maxY - visible.maxY) <= tolerance
        let wasMaximized = maximizedWindows.contains(info.id)
        guard maximized != wasMaximized else { return }

        let physics = settings.physics
        let origin = SIMD2<Float>(info.frame.origin)
        if maximized {
            maximizedWindows.insert(info.id)
            // GNOME forces 10×10 tiles when maximizing.
            startEffect(info, axWindow: element, tiles: (10, 10)) { size in
                let model = WobblyModel(size: SIMD2(Float(size.width), Float(size.height)), origin: origin, settings: physics)
                model.maximize()
                return model
            }
        } else {
            maximizedWindows.remove(info.id)
            startEffect(info, axWindow: element, tiles: nil) { size in
                let model = WobblyModel(size: SIMD2(Float(size.width), Float(size.height)), origin: origin, settings: physics)
                model.unmaximize()
                return model
            }
        }
    }

    private func startEffect(_ info: WindowInfo, axWindow: AXUIElement, tiles: (x: Int, y: Int)?,
                             make: @escaping (CGSize) -> WindowDeformer) {
        guard session == nil else { return }
        let session = DragSession(window: info, cursor: CGPoint(x: info.frame.midX, y: info.frame.midY))
        session.mouseDown = false
        session.phase = .settling
        session.axWindow = axWindow
        session.axResolved = true
        session.makeEffect = make
        session.tiles = tiles
        recovery.removeValue(forKey: info.id)?.cancel()
        self.session = session
        startCapture(for: session)
    }

    // MARK: - Capture and AX

    private func resolveAXWindow(for session: DragSession, hitPoint: CGPoint) {
        let info = session.window
        AXBridge.queue(for: info.pid).async { [weak self] in
            let axWindow = AXBridge.findWindow(info, hitPoint: hitPoint)
            let fullScreen = axWindow.map(AXBridge.isFullScreen) ?? false
            if let axWindow, !fullScreen { AXBridge.raise(axWindow, pid: info.pid) }
            Task { @MainActor in
                self?.axResolved(session, axWindow: fullScreen ? nil : axWindow)
            }
        }
    }

    private func axResolved(_ session: DragSession, axWindow: AXUIElement?) {
        guard self.session === session else { return }
        session.axResolved = true
        session.axWindow = axWindow
        guard let axWindow else {
            abort(session)
            return
        }
        if session.deformer == nil {
            mover.move(axWindow, to: session.origin)
            if !session.mouseDown && session.pendingModel == nil { self.tearDown() }
        }
        if self.session === session, session.needsActivationCapture { recaptureAfterRaise(session) }
    }

    /// The first capture is taken before raising the window: a background window has the inactive look there
    /// (smaller shadow, grey title bar) but comes back active at the end, which shows as a jump. Capture again
    /// once the activation has landed and swap it in if the shadow changed.
    private func recaptureAfterRaise(_ session: DragSession) {
        Task {
            for delay in [0.15, 0.25] {
                try? await Task.sleep(for: .seconds(delay))
                guard self.session === session, !session.isAborted, session.live?.hasDeliveredFrame != true,
                      let frame = try? await capture.capture(session.window, shadow: settings.shadow), self.session === session,
                      session.live?.hasDeliveredFrame != true else { return }
                if session.deformer == nil {
                    attach(frame, to: session)
                    return
                }
                switch session.phase {
                case .dragging, .settling: break
                default: return
                }
                guard frame.pointSize == session.window.frame.size,
                      session.shadow.map(frame.shadow.differs(from:)) ?? false else { continue }
                if renderer.setFrame(frame) { session.shadow = frame.shadow }
                return
            }
        }
    }

    private func startCapture(for session: DragSession) {
        Task {
            do {
                let frame = try await capture.capture(session.window, shadow: settings.shadow)
                attach(frame, to: session)
            } catch {
                // No Screen Recording permission (or the window can't be captured): fall back to a rigid drag.
                NSLog("Wobbly: capture failed: \(error)")
                if self.session === session, session.makeEffect != nil { self.session = nil }
            }
        }
    }

    private func attach(_ frame: CapturedFrame, to session: DragSession) {
        guard self.session === session, session.deformer == nil, !session.hidden else { return }
        guard session.makeEffect != nil || (!session.isAborted && session.pendingModel != nil &&
              (session.mouseDown || CACurrentMediaTime() - session.releasedAt <= DragSession.flickGrace)) else { return }
        guard renderer.setFrame(frame) else { return }
        measurePresentation(session)
        session.drawShadow = settings.shadow
        if session.tiles == nil { session.tiles = (settings.tilesX, settings.tilesY) }
        precapture = nil
        session.shadow = frame.shadow

        let deformer: WindowDeformer
        if let make = session.makeEffect {
            deformer = make(frame.pointSize)
        } else {
            let mode = settings.captureMode
            if session.mouseDown && mode != .snapshot {
                // Even constructing SCStream can block. Submit the first frame first and
                // skip the entire stream setup on short flicks.
                session.startLive = Task { [weak self, weak session] in
                    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                    guard let self, let session, self.session === session, session.mouseDown,
                          session.model != nil else { return }
                    session.live = self.capture.liveCapture(for: frame, mode: mode)
                }
            }
            guard let model = session.takeModel(at: CACurrentMediaTime()) else { return }
            deformer = model
        }
        session.deformer = deformer

        // The real window stays underneath with its native shadow until it is parked.
        renderer.shadowOpacity = 0
        updateScene(session, deformer)
        guard renderer.hasScene else { abort(session); return }
        prepareOverlays()
        overlays.forEach { $0.render() }
        overlays.forEach { $0.show() }
        startDisplayLink(near: session.cursor)
    }

    private func measurePresentation(_ session: DragSession) {
        let start = session.firstMotion ?? 0
        lastMeasuredMotion = start
        renderer.onPresented = { [weak self, weak session] time in
            guard time > 0, time >= start else { return }
            Task { @MainActor in
                guard let self, let session, self.session === session else { return }
                session.framePresented = true
                guard start > 0, self.lastMeasuredMotion == start, self.lastFrameMS == nil else { return }
                self.lastFrameMS = (time - start) * 1000
            }
        }
    }

    private func prepareOverlays() {
        guard overlays.isEmpty else { return }
        overlays = NSScreen.screens.map { OverlayWindow(screen: $0, renderer: renderer) }
        overlays.first?.warmUp()
    }

    private func updateScene(_ session: DragSession, _ deformer: WindowDeformer) {
        let tiles = session.tiles ?? (settings.tilesX, settings.tilesY)
        renderer.update(from: deformer, tilesX: tiles.x, tilesY: tiles.y)
    }

    // MARK: - Animation

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTick == 0 ? 1.0 / 120.0 : now - lastTick
        lastTick = now

        guard let session, let deformer = session.deformer else {
            stopDisplayLink()
            return
        }

        switch session.phase {
        case .dragging, .settling:
            if session.mouseDown, linkScreen?.cgFrame.contains(session.cursor) == false {
                startDisplayLink(near: session.cursor)
            }
            if let frame = session.live?.take(), renderer.setFrame(frame) {
                session.shadow = frame.shadow
            }
            deformer.step(Float(dt))
            if case .settling = session.phase, deformer.isSettled {
                deformer.snapToRest()
                beginRestore(session)
            } else {
                hideRealWindowIfDue(session)
            }
        case .restoring(let deadline):
            // Normally the watcher started in `beginRestore` gets here first, as soon as the window is back.
            if now > deadline { realWindowRestored(session) }
        case .closing(let ticksLeft):
            if ticksLeft == 1 {
                renderer.clearScene()
            } else if ticksLeft <= 0 {
                tearDown()
                return
            }
            session.phase = .closing(ticksLeft: ticksLeft - 1)
        case .aborted:
            break
        }

        renderer.shadowOpacity = session.overlayShadow && session.drawShadow ? 1 : 0
        if renderer.hasScene { updateScene(session, deformer) }
        overlays.forEach { $0.render() }
    }

    private func hideRealWindowIfDue(_ session: DragSession) {
        guard !session.hidden, session.axResolved, let axWindow = session.axWindow else { return }
        // A submitted drawable may be dropped. Keep moving the native window
        // until Metal confirms that a frame reached the display.
        guard session.framePresented else {
            if session.mouseDown { mover.move(axWindow, to: session.origin) }
            measurePresentation(session)
            return
        }
        session.hidden = true
        let parking = parkingPoint()
        let screens = NSScreen.screens.map(\.cgVisibleFrame)
        AXBridge.queue(for: axWindow).async { AXBridge.setPosition(axWindow, parking) }
        // A queued rigid move can arrive before the park. Accept only an inaccessible title bar.
        watchRealWindow(session, timeout: 0.25, until: { frame in
            guard let frame, !WindowHandoff.reachable(frame, on: screens) else { return false }
            session.parkedFrame = frame
            return true
        }) { [weak self] in
            guard let self else { return }
            if session.parkedFrame == nil {
                // The app refused or delayed parking. Resume a normal drag instead of leaving two windows.
                session.live = nil
                session.deformer = nil
                self.clearOverlays()
                let target = self.safeTarget(session)
                AXBridge.queue(for: axWindow).async { AXBridge.setPosition(axWindow, target) }
                if !session.mouseDown { self.tearDown() }
                return
            }
            self.setOverlayShadow(true, session)
        }
    }

    private func beginRestore(_ session: DragSession) {
        session.live = nil
        session.phase = .restoring(deadline: CACurrentMediaTime() + 0.5)
        let target = safeTarget(session)
        if let axWindow = session.axWindow {
            AXBridge.queue(for: axWindow).async { AXBridge.setPosition(axWindow, target) }
        }
        // Never parked: the native shadow never left, nothing to hand over.
        guard session.hidden else {
            realWindowRestored(session)
            return
        }
        let rest = CGRect(origin: target, size: session.window.frame.size)
        watchRealWindow(session, timeout: 0.5, until: { Self.offset($0, from: rest) <= 8 }) { [weak self] in
            self?.realWindowRestored(session)
        }
    }

    private func realWindowRestored(_ session: DragSession) {
        guard self.session === session, case .restoring = session.phase else { return }
        setOverlayShadow(false, session)
        session.phase = .closing(ticksLeft: 2)
    }

    /// The real window moves 1-2 frames after the AX call returns (whenever its app commits), so neither waiting
    /// for the call nor checking once per frame catches the frame WindowServer shows the move in: one shadow
    /// would be missing, or both drawn, for a frame or two. Polling every few milliseconds while it happens, and
    /// switching shadows right away, gets the overlay's change into that same frame.
    private func watchRealWindow(_ session: DragSession, timeout: CFTimeInterval, until arrived: @escaping (CGRect?) -> Bool,
                                 then action: @escaping () -> Void) {
        watcher?.cancel()
        let start = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.session === session else {
                    timer.cancel()
                    return
                }
                guard arrived(WindowLocator.frame(of: session.window.id)) || CACurrentMediaTime() - start > timeout else { return }
                timer.cancel()
                self.watcher = nil
                action()
            }
        }
        watcher = timer
        timer.resume()
    }

    private static func offset(_ frame: CGRect?, from reference: CGRect?) -> CGFloat {
        guard let frame, let reference else { return .infinity }
        return max(abs(frame.minX - reference.minX), abs(frame.minY - reference.minY))
    }

    /// Redraws right away instead of at the next tick: WindowServer is about to composite the frame the real
    /// window moved in, and the overlay's change has to make it into that same frame.
    private func setOverlayShadow(_ on: Bool, _ session: DragSession) {
        session.overlayShadow = on
        renderer.shadowOpacity = on && session.drawShadow ? 1 : 0
        overlays.forEach { $0.render() }
    }

    /// Bottom-right corner of all screens: the window is left with 1 pt visible,
    /// the same trick AeroSpace uses to hide windows without private APIs.
    private func parkingPoint() -> CGPoint {
        let union = NSScreen.screens.reduce(CGRect.null) { $0.union($1.cgFrame) }
        return CGPoint(x: union.maxX - 1, y: union.maxY - 1)
    }

    private func abort(_ session: DragSession) {
        if session.hidden, let axWindow = session.axWindow {
            let target = safeTarget(session)
            AXBridge.queue(for: axWindow).async { AXBridge.setPosition(axWindow, target) }
        }
        checkRecovery(session)
        session.phase = .aborted
        session.deformer = nil
        clearOverlays()
        if !session.mouseDown { self.session = nil }
    }

    /// `wait` blocks until the window is back: needed when a click is about to land on it or the app is quitting.
    /// Grabbing another window doesn't need it, and waiting there would freeze the event tap.
    private func finishImmediately(_ session: DragSession, wait: Bool = true) {
        if let axWindow = session.axWindow, !session.isAborted, session.deformer != nil || session.mouseDown {
            let target = safeTarget(session)
            let queue = AXBridge.queue(for: axWindow)
            if wait {
                queue.sync { AXBridge.setPosition(axWindow, target) }
            } else {
                queue.async { AXBridge.setPosition(axWindow, target) }
            }
        }
        tearDown()
    }

    private func safeTarget(_ session: DragSession) -> CGPoint {
        WindowHandoff.safeOrigin(CGRect(origin: session.origin, size: session.window.frame.size),
                                 cursor: session.cursor, screens: NSScreen.screens.map(\.cgVisibleFrame))
    }

    /// AX accepts a request before WindowServer shows its result. Check after the overlay
    /// is gone, including cancellation and restore timeouts. Never undo a visible move.
    private func checkRecovery(_ session: DragSession) {
        guard session.hidden, let ax = session.axWindow else { return }
        let id = session.window.id
        let target = safeTarget(session)
        let size = session.window.frame.size
        recovery[id]?.cancel()
        recovery[id] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.recovery[id] = nil } }
            for delay in [100, 250, 600] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.session?.window.id != id else { return }
                guard let frame = WindowLocator.frame(of: id) else { continue }
                let screens = NSScreen.screens.map(\.cgVisibleFrame)
                guard !WindowHandoff.reachable(frame, on: screens) else { return }
                let point = WindowHandoff.safeOrigin(CGRect(origin: target, size: size), cursor: target, screens: screens)
                AXBridge.queue(for: ax).async {
                    guard AXBridge.windowID(of: ax) == id, let current = AXBridge.frame(of: ax),
                          !WindowHandoff.reachable(current, on: screens) else { return }
                    AXBridge.setPosition(ax, point)
                }
            }
        }
    }

    private func tearDown() {
        if let session { checkRecovery(session) }
        clearOverlays()
        session = nil
    }

    private func clearOverlays() {
        session?.releaseTimeout?.cancel()
        session?.pendingModel = nil
        session?.startLive?.cancel()
        session?.live = nil
        watcher?.cancel()
        watcher = nil
        renderer.clearScene()
        overlays.forEach {
            $0.render()
            $0.hide()
        }
        stopDisplayLink()
    }

    private func startDisplayLink(near point: CGPoint) {
        guard let screen = NSScreen.containing(cgPoint: point) ?? NSScreen.screens.first,
              screen !== linkScreen else { return }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        displayLink?.invalidate()
        linkScreen = screen
        let fps = Float(screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastTick = 0
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        linkScreen = nil
    }

    @objc private func suspendEffects() {
        cancelAll()
    }

    @objc private func screensChanged() {
        cancelAll()
        overlays.forEach { $0.close() }
        overlays = []
        prepareOverlays()
    }
}

private extension SIMD2 where Scalar == Float {
    init(_ point: CGPoint) {
        self.init(Float(point.x), Float(point.y))
    }
}
