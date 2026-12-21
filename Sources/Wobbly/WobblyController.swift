// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
@preconcurrency import ApplicationServices
import WobblyCore

@MainActor
final class DragSession {
    let window: WindowInfo
    let grabLocal: CGPoint
    var cursor: CGPoint
    var origin: CGPoint
    var mouseDown = true
    var releasedAt: CFTimeInterval = 0
    var firstMotion: CFTimeInterval?
    var pendingModel: WobblyModel?
    var lastMotionTime: CFTimeInterval?
    var deformer: WindowDeformer?
    var model: WobblyModel? { deformer as? WobblyModel }
    var captureTask: Task<Void, Never>?
    var startLive: Task<Void, Never>?
    var live: LiveCapture?
    var tiles: (x: Int, y: Int)?
    var effect = false
    var observedMotion = false
    var lastSample: CFTimeInterval = 0
    // Only explicit shortcuts, including validated Fn-Control title drags, write positions.
    var shortcut = false
    var axWindow: AXUIElement?
    let mover = CoalescingMover()
    var captureFailed = false
    var submittedFrames = 0
    var startedWithChord = false
    var diagnostic: DragTrace?
    var releaseScheduled = false
    var shortcutPoint: CGPoint?
    var releaseCommitted = false
    var deferredClick: CGEvent?
    var motionUntil: CFTimeInterval = 0

    enum Sample: Equatable { case end, pause, wait, capture, draw }

    // Validate observed window motion independently of the GPU. Resizing,
    // disappearing windows and layout changes invalidate the old texture.
    func sample(_ frame: CGRect?, at now: CFTimeInterval) -> Sample {
        guard let frame, WindowHandoff.sameSize(frame, window.frame) else { return .end }
        if effect || releaseCommitted {
            return hypot(frame.minX - origin.x, frame.minY - origin.y) > 2 ? .end : .draw
        }
        let first = !observedMotion
        if frame.origin != origin { follow(frame, at: now) }
        if !mouseDown {
            if !observedMotion { return now - releasedAt > 0.05 ? .end : .wait }
            if now - releasedAt > 0.025 || now - lastSample > 0.015 {
                releaseCommitted = true
                (model ?? pendingModel)?.release(origin: SIMD2(origin))
            }
        }
        if !observedMotion { return now > motionUntil ? .pause : .wait }
        return first ? .capture : .draw
    }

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
        return model
    }

    static let flickGrace: TimeInterval = 0.12

    func follow(_ frame: CGRect, at time: CFTimeInterval) {
        let point = CGPoint(x: frame.minX + grabLocal.x, y: frame.minY + grabLocal.y)
        if frame.origin != origin { observedMotion = true }
        trackMotion(to: point, at: time)
        lastSample = time
    }

    func release(at time: CFTimeInterval) {
        mouseDown = false
        releasedAt = time
        startLive?.cancel()
        live = nil
    }
}

@MainActor
final class WobblyController: NSObject {
    private struct Press {
        let info: WindowInfo
        let point: CGPoint
        let chord: Bool
    }
    private var preparedTitle: AXBridge.TitleProbe?
    private var press: Press?
    private var drainShortcut = false

    /// Window under a click we let through, in case it turns out to be a resize.
    private struct ResizeWatch {
        let window: WindowInfo
        let point: CGPoint
    }

    private let settings: Settings
    private let renderer: MeshRenderer
    private let capture = WindowCapture()
    private let windowObserver = WindowObserver()
    private var overlays: [OverlayWindow] = []
    private var session: DragSession?
    private(set) var lastInputMS: Double?
    private(set) var lastFrameMS: Double?
    // A one-shot comparison uses the same window and sampling path in both
    // modes. No second capture, synthetic input, or persistent diagnostic log.
    private(set) var comparisonMode: DragTrace.Mode?
    private(set) var reports: [DragTrace.Report] = []
    private var comparisonWindow: WindowInfo?
    private var comparisonID = 0
    private var finalizing = false
    private(set) var comparisonHint: String?

    func toggleComparison() {
        comparisonID += 1
        comparisonWindow = nil
        finalizing = false
        reports.removeAll()
        comparisonHint = nil
        comparisonMode = comparisonMode == nil ? .native : nil
    }

    private func startTrace(_ drag: DragSession, at time: Double) {
        guard let mode = comparisonMode, !finalizing else { return }
        guard !drag.shortcut || drag.startedWithChord else { return }
        guard (mode == .chord) == drag.startedWithChord else {
            comparisonHint = mode == .chord ? "Start with Fn + Control held" : "Drag without modifiers"
            return
        }
        if let prior = comparisonWindow, prior.id != drag.window.id || prior.pid != drag.window.pid ||
            !WindowHandoff.sameSize(prior.frame, drag.window.frame) {
            comparisonHint = "Use the same window and size"
            return
        }
        comparisonHint = nil
        if mode == .native { drag.pendingModel = nil }
        drag.diagnostic = DragTrace(mode: mode, start: time)
    }

    private func finishTrace(_ drag: DragSession, event: CGEvent, time: Double) {
        guard drag.diagnostic != nil, !drag.releaseScheduled, !finalizing else { return }
        let target = CGPoint(x: event.location.x - drag.grabLocal.x, y: event.location.y - drag.grabLocal.y)
        drag.diagnostic?.release(time, target: target, observed: WindowLocator.frame(of: drag.window.id)?.origin)
        drag.releaseScheduled = true
        finalizing = true
        let token = comparisonID
        Task { [weak self, drag] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.comparisonID == token, let trace = drag.diagnostic else { return }
            self.finalizing = false
            guard drag.observedMotion else {
                self.comparisonHint = "No window motion detected. Repeat the drag."
                return
            }
            let frame = WindowLocator.frame(of: drag.window.id)
            let final = frame.flatMap { WindowHandoff.sameSize($0, drag.window.frame) ? $0.origin : nil }
            let report = trace.report(final: final)
            self.reports.append(report)
            self.comparisonWindow = drag.window
            switch trace.mode {
            case .native: self.comparisonMode = .animated
            case .animated: self.comparisonMode = .chord
            case .chord: self.comparisonMode = nil
            }
        }
    }

    private var resizeWatch: ResizeWatch?
    private var displayLink: CADisplayLink?
    private weak var linkScreen: NSScreen?
    private var lastTick: CFTimeInterval = 0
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

    @objc private func refreshCaptureContent() {
        guard session == nil, press == nil else { return }
        Task { await capture.refreshContent() }
    }

    // Ordinary clicks, drags and releases always pass through, even on capture
    // failure. Only an explicit drag-anywhere shortcut owns its mouse sequence.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let time = Double(event.timestamp) * 1e-9
        switch type {
        case .flagsChanged:
            guard settings.enabled, settings.titleBarDrag, session == nil, press == nil,
                  WindowHandoff.isLayoutChord(event.flags), WindowHandoff.permitsTitleDrag(event.flags),
                  let info = WindowLocator.window(at: event.location),
                  WindowHandoff.isCandidate(event.location, in: info.frame) else { return false }
            preparedTitle = AXBridge.TitleProbe(info, at: event.location)
            return false
        case .leftMouseDown:
            let prepared = preparedTitle
            cancelAll()
            drainShortcut = false
            guard settings.enabled else { return false }
            let point = event.location
            let windows = WindowList()
            let flags = event.flags
            if settings.modifier.matches(flags),
               let info = WindowLocator.mouseTarget(event, in: windows) {
                let drag = begin(info, at: point)
                drag.shortcut = true
                resolveShortcut(drag)
                return true
            }
            // Plain title-bar input is always observational.
            if settings.titleBarDrag, WindowHandoff.permitsTitleDrag(flags),
               let info = WindowLocator.mouseTarget(event, in: windows),
               WindowHandoff.isCandidate(point, in: info.frame) {
                // Control-click can open a context menu before a native drag.
                // Own Fn-Control only on a validated, noninteractive title hit.
                if WindowHandoff.isLayoutChord(flags),
                   let ax = AXBridge.titleBarCandidate(info, at: point, prepared: prepared), let down = event.copy() {
                    let drag = begin(info, at: point)
                    drag.shortcut = true
                    drag.startedWithChord = true
                    drag.axWindow = ax
                    drag.deferredClick = down
                    return true
                }
                press = Press(info: info, point: point, chord: WindowHandoff.isLayoutChord(flags))
                if settings.resizeEffect { resizeWatch = ResizeWatch(window: info, point: point) }
            } else {
                resizeWatch = watchForResize(at: point, windows: windows)
            }
            return false
        case .leftMouseDragged:
            if drainShortcut { return true }
            if let down = press {
                guard hypot(event.location.x - down.point.x, event.location.y - down.point.y) >= 1 else { return false }
                press = nil
                let drag = begin(down.info, at: down.point)
                drag.firstMotion = time
                drag.startedWithChord = down.chord
                startTrace(drag, at: time)
                drag.motionUntil = CACurrentMediaTime() + 0.05
                startDisplayLink(near: event.location)
                // WindowServer may have moved before this asynchronous input
                // callback ran. Start capture now instead of waiting for vsync.
                let initial = WindowLocator.frame(of: drag.window.id)
                let sampledAt = CACurrentMediaTime()
                if drag.sample(initial, at: sampledAt) == .capture {
                    recordMotion(drag, at: sampledAt)
                    observedFirstMove(drag, at: sampledAt)
                }
            }
            guard let drag = session, drag.mouseDown else { return false }
            if drag.firstMotion == nil {
                drag.firstMotion = time
                startTrace(drag, at: time)
            }
            if drag.startedWithChord && event.flags.intersection([.maskSecondaryFn, .maskControl]).isEmpty {
                drag.diagnostic?.releasedChordDuringDrag()
            }
            if drag.shortcut {
                moveShortcut(drag, to: event.location)
                // Never queue activation IPC ahead of the first position write.
                if drag.deferredClick != nil, let ax = drag.axWindow {
                    let pid = drag.window.pid
                    AXBridge.queue(for: pid).async { AXBridge.raise(ax, pid: pid) }
                    drag.deferredClick = nil
                }
                return true
            }
            drag.motionUntil = CACurrentMediaTime() + 0.05
            if displayLink == nil { startDisplayLink(near: event.location) }
            return false
        case .leftMouseUp:
            press = nil
            if drainShortcut { drainShortcut = false; return true }
            if let drag = session { finishTrace(drag, event: event, time: time) }
            let shortcut = session?.shortcut == true && session?.mouseDown == true
            if let drag = session, drag.mouseDown {
                if let down = drag.deferredClick, let up = event.copy() {
                    for click in [down, up] {
                        click.setIntegerValueField(.eventSourceUserData, value: EventTap.replayMarker)
                        click.post(tap: .cgSessionEventTap)
                    }
                } else if shortcut { moveShortcut(drag, to: event.location) }
                drag.release(at: CACurrentMediaTime())
                if shortcut && drag.axWindow == nil { return true }
                if drag.firstMotion == nil || drag.captureFailed {
                    tearDown()
                } else {
                    startDisplayLink(near: event.location)
                }
            }
            if !shortcut { checkForResize(endingAt: event.location) }
            return shortcut
        case .keyDown:
            if WindowHandoff.isLayoutCommand(event.flags, keyCode: event.getIntegerValueField(.keyboardEventKeycode)) {
                session?.mover.cancelPending()
                cancelAll()
            }
            return false
        default: return false
        }
    }

    func cancelAll() {
        preparedTitle = nil
        if let drag = session, drag.shortcut && drag.mouseDown {
            drag.mover.cancelPending()
            drainShortcut = true
        }
        press = nil
        zoomTimer?.invalidate()
        pendingZoom = nil
        resizeWatch = nil
        if session != nil { tearDown() }
    }

    private func begin(_ info: WindowInfo, at point: CGPoint) -> DragSession {
        let drag = DragSession(window: info, cursor: point)
        let model = WobblyModel(size: SIMD2(Float(info.frame.width), Float(info.frame.height)),
                                 origin: SIMD2(info.frame.origin), settings: settings.physics)
        model.grab(at: SIMD2(point))
        drag.pendingModel = model
        session = drag
        lastInputMS = nil
        lastFrameMS = nil
        return drag
    }

    private func resolveShortcut(_ drag: DragSession) {
        let info = drag.window
        let point = drag.cursor
        AXBridge.queue(for: info.pid).async { [weak self] in
            let match = AXBridge.findWindow(info, hitPoint: point)
            let valid = match.flatMap { AXBridge.windowID(of: $0) == info.id && !AXBridge.isFullScreen($0) ? $0 : nil }
            Task { @MainActor in
                guard let self, self.session === drag else { return }
                guard let valid else { self.cancelAll(); return }
                drag.axWindow = valid
                AXBridge.queue(for: info.pid).async { AXBridge.raise(valid, pid: info.pid) }
                if drag.firstMotion != nil {
                    self.moveShortcut(drag, to: drag.shortcutPoint ?? point)
                } else if !drag.mouseDown { self.tearDown() }
            }
        }
    }

    private func moveShortcut(_ drag: DragSession, to point: CGPoint) {
        drag.shortcutPoint = point
        guard let ax = drag.axWindow, drag.firstMotion != nil else { return }
        let desired = CGPoint(x: point.x - drag.grabLocal.x, y: point.y - drag.grabLocal.y)
        let safe = WindowHandoff.safeOrigin(CGRect(origin: desired, size: drag.window.frame.size),
                                            cursor: point, screens: NSScreen.screens.map(\.cgVisibleFrame))
        drag.mover.move(ax, to: safe)
        // A validated explicit drag already has a target. Overlap the
        // screenshot with AX, but draw only on confirmed window motion.
        if drag.captureTask == nil { startCapture(drag) }
        drag.motionUntil = CACurrentMediaTime() + 0.08
        startDisplayLink(near: point)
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
        startEffect(info, tiles: (20, 20)) { size in
            ResizeBounce(size: SIMD2(Float(size.width), Float(size.height)), origin: SIMD2(info.frame.origin),
                         edges: edges, pickup: pickup, pointerTravel: travel, settings: physics)
        }
    }

    /// Called by the AX observer when a window of the active app changes size. With no mouse button
    /// pressed it's a programmatic change (zoom, Fill, Rectangle…); wait for the animation to finish.
    private func windowResized(_ element: AXUIElement, pid: pid_t) {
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
            startEffect(info, tiles: (10, 10)) { size in
                let model = WobblyModel(size: SIMD2(Float(size.width), Float(size.height)), origin: origin, settings: physics)
                model.maximize()
                return model
            }
        } else {
            maximizedWindows.remove(info.id)
            startEffect(info, tiles: nil) { size in
                let model = WobblyModel(size: SIMD2(Float(size.width), Float(size.height)), origin: origin, settings: physics)
                model.unmaximize()
                return model
            }
        }
    }

    private func startEffect(_ info: WindowInfo, tiles: (x: Int, y: Int)?, make: (CGSize) -> WindowDeformer) {
        guard session == nil, press == nil, settings.enabled else { return }
        let drag = DragSession(window: info, cursor: info.frame.origin)
        drag.mouseDown = false
        drag.effect = true
        drag.tiles = tiles
        drag.deformer = make(info.frame.size)
        session = drag
        startCapture(drag)
    }

    private func recordMotion(_ drag: DragSession, at time: Double) {
        guard drag.diagnostic != nil else { return }
        let screen = NSScreen.containing(cgPoint: drag.cursor) ?? linkScreen
        drag.diagnostic?.recordMotion(time, screen: screen?.cgFrame ?? .zero)
    }

    private func observedFirstMove(_ drag: DragSession, at now: CFTimeInterval) {
        resizeWatch = nil
        lastInputMS = drag.firstMotion.map { max(0, now - $0) * 1000 }
        startCapture(drag)
    }

    private func startCapture(_ drag: DragSession) {
        guard drag.captureTask == nil, drag.diagnostic?.mode != .native else { return }
        let mode = settings.captureMode
        drag.tiles = drag.tiles ?? (settings.tilesX, settings.tilesY)
        let shadow = settings.shadow
        drag.captureTask = Task { [weak self, weak drag, capture] in
            guard let drag else { return }
            // Native shadows remain on screen. Never scan an image or retry
            // with a second size on the path to the first drawable.
            let frame = try? await capture.capture(drag.window, shadow: false)
            guard !Task.isCancelled, let self, self.session === drag else { return }
            let now = CACurrentMediaTime()
            guard let frame, frame.pointSize == drag.window.frame.size,
                  drag.effect || drag.mouseDown || now - drag.releasedAt <= DragSession.flickGrace,
                  self.renderer.setFrame(frame) else {
                drag.captureFailed = true
                if drag.diagnostic != nil || (drag.shortcut && drag.mouseDown) { return }
                self.tearDown()
                return
            }
            if !drag.effect { drag.deformer = drag.takeModel(at: now) }
            guard drag.deformer != nil else { self.tearDown(); return }
            self.renderer.shadowOpacity = shadow ? 1 : 0
            if let start = drag.firstMotion {
                self.renderer.trackAllPresentations = drag.diagnostic != nil
                self.renderer.onPresented = { [weak self, weak drag] time, screen, warp, afterModifiers in
                    guard time >= start else { return }
                    Task { @MainActor in
                        guard let drag else { return }
                        drag.diagnostic?.recordPresented(time, screen: screen, warp: warp, afterModifiers: afterModifiers)
                        guard let self, self.session === drag, self.lastFrameMS == nil else { return }
                        self.lastFrameMS = (time - start) * 1000
                    }
                }
            }
            self.startDisplayLink(near: drag.cursor)
            // Submit as soon as the texture is ready. Re-read the actual
            // position first so a delayed result cannot resurrect an old frame.
            self.advance(at: CACurrentMediaTime())
            guard self.session === drag else { return }
            if !drag.effect && drag.mouseDown && mode != .snapshot {
                drag.startLive = Task { [weak self, weak drag] in
                    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                    guard let self, let drag, self.session === drag, drag.mouseDown else { return }
                    drag.live = self.capture.liveCapture(for: frame, mode: mode)
                }
            }
        }
    }

    private func prepareOverlays() {
        guard overlays.isEmpty else { return }
        overlays = NSScreen.screens.map { OverlayWindow(screen: $0, renderer: renderer) }
        overlays.first?.warmUp()
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        advance(at: CACurrentMediaTime())
    }

    private func advance(at now: CFTimeInterval) {
        let dt = lastTick == 0 ? 0 : max(0, now - lastTick)
        lastTick = now
        guard let drag = session else { stopDisplayLink(); return }
        if drag.mouseDown && !drag.shortcut && drag.diagnostic == nil && NSEvent.pressedMouseButtons & 1 == 0 {
            drag.release(at: now)
        }
        // Query only the target ID, at most once per display refresh. No AX
        // dependency and no position writes on ordinary native title drags.
        let previous = drag.origin
        let observed = WindowLocator.frame(of: drag.window.id)
        let sampledAt = CACurrentMediaTime()
        let action = drag.sample(observed, at: sampledAt)
        if previous != drag.origin { recordMotion(drag, at: sampledAt) }
        switch action {
        case .end: tearDown(); return
        case .pause: stopDisplayLink(); return
        case .wait: return
        case .capture: observedFirstMove(drag, at: sampledAt)
        case .draw: break
        }
        if linkScreen?.cgFrame.contains(drag.cursor) == false { startDisplayLink(near: drag.cursor) }
        if drag.diagnostic?.mode == .native || (drag.diagnostic != nil && drag.captureFailed) {
            if drag.releaseCommitted { tearDown() }
            return
        }
        if drag.captureFailed {
            if drag.mouseDown { stopDisplayLink() } else { tearDown() }
            return
        }
        guard let deformer = drag.deformer, let tiles = drag.tiles else {
            if !drag.mouseDown && now - drag.releasedAt > DragSession.flickGrace { tearDown() }
            return
        }
        if let frame = drag.live?.take() { _ = renderer.setFrame(frame) }
        deformer.step(Float(dt))
        if deformer.isSettled { tearDown(); return }
        let wasVisible = renderer.hasScene
        renderer.presentationScreen = linkScreen?.cgFrame
        renderer.modifiersReleased = drag.diagnostic?.releasedModifiers == true
        guard renderer.update(from: deformer, tilesX: tiles.x, tilesY: tiles.y) else { return }
        guard renderer.hasScene else { return }
        overlays.forEach { $0.render() }
        drag.submittedFrames += 1
        if !wasVisible { overlays.forEach { $0.show() } }
        if drag.mouseDown, !drag.shortcut, now > drag.motionUntil, let model = drag.model, !model.movement,
           now - drag.lastSample > 0.15, model.maxDisplacement < 0.3 {
            // The shader is transparent at rest. Retain the texture so a
            // resumed drag needs neither another capture nor another stream.
            stopDisplayLink()
        }
    }

    private func tearDown() {
        if let drag = session, !drag.effect, drag.diagnostic == nil, let input = lastInputMS {
            // One aggregate result for local diagnostics. No window identity,
            // cursor positions, content, or keystrokes are stored.
            UserDefaults.standard.set(["motionMS": input, "firstFrameMS": lastFrameMS ?? -1,
                                       "draws": Double(drag.submittedFrames)],
                                      forKey: "lastDragMetrics")
        }
        session?.captureTask?.cancel()
        session?.startLive?.cancel()
        session?.live = nil
        session = nil
        let visible = renderer.hasScene
        renderer.clearScene()
        if visible {
            overlays.forEach {
                $0.render()
                $0.hide()
            }
        }
        stopDisplayLink()
    }

    private func startDisplayLink(near point: CGPoint) {
        guard let screen = NSScreen.containing(cgPoint: point) ?? linkScreen ?? NSScreen.screens.first,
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
