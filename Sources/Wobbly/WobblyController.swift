// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CoreVideo
@preconcurrency import ApplicationServices
import WobblyCore

struct PickupResult: @unchecked Sendable {
    let frame: CapturedFrame
    let plates: [BackdropSample]
    let visible: CVPixelBuffer?
    let glass: GlassFit?
    let initialDiffuse: BackdropSample?
}

/// Holds only the current, validated pickup. Never persist window images or
/// reuse them on an unrelated click. Isolated window, backdrop plate(s) and
/// visible reference start concurrently at pickup.
@MainActor
final class WindowPickup {
    let windowID: CGWindowID
    let window: WindowInfo
    var status = 0
    let startedAt = CACurrentMediaTime()
    private(set) var task: Task<PickupResult?, Never>!
    // Immutable reference owned by the task until producers complete.
    private struct PickupSurface: @unchecked Sendable { let value: CVPixelBuffer }
    private var referenceTask: Task<PickupSurface?, Never>?
    private var isolatedTask: Task<CapturedFrame?, Never>?
    private var platesTask: Task<[BackdropSample], Never>?
    private(set) var hadReference = false
    private(set) var requesting = false
    private(set) var readingVisible = false
    private(set) var visibleAt: Double?
    private(set) var usableResult: PickupResult?
    var usedPrediction = false

    init(_ info: WindowInfo, capture: WindowCapture, shadow: Bool, activating: Bool = false,
         overlayIDs: Set<CGWindowID> = []) {
        windowID = info.id
        window = info
        requesting = capture.canReference(info) &&
            (activating || NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid)
        readingVisible = requesting
        let cachedGlass = capture.cachedGlass(for: info)
        let screen = capture.display(for: info)
        if requesting {
            referenceTask = Task { [weak self] in
                if activating {
                    await Self.waitForActivation(info)
                }
                guard !Task.isCancelled else { return nil }
                let visible = await VisibleWindow.reference(
                    info, display: screen, content: capture.content,
                    refreshContent: { await capture.refreshContent() },
                    status: { [weak self] value in self?.status = value }
                )
                self?.visibleAt = CACurrentMediaTime()
                self?.hadReference = visible != nil
                self?.readingVisible = false
                return visible.map { PickupSurface(value: $0) }
            }
        }
        let isolated = Task<CapturedFrame?, Never> {
            if activating { await Self.waitForActivation(info) }
            guard !Task.isCancelled else { return nil }
            return try? await capture.capture(info, shadow: shadow, overlayIDs: overlayIDs)
        }
        let plates = Task<[BackdropSample], Never> {
            if activating { await Self.waitForActivation(info, vibrancyBeat: false) }
            guard !Task.isCancelled else { return [] }
            return await capture.capturePlates(for: info, overlayIDs: overlayIDs)
        }
        isolatedTask = isolated
        platesTask = plates
        let photo = referenceTask
        task = Task { [weak self] in
            defer { self?.referenceTask = nil; self?.isolatedTask = nil; self?.platesTask = nil }
            let source = await isolated.value
            let initialPlates = await plates.value
            let visible = await photo?.value?.value
            guard !Task.isCancelled,
                  let source, !source.isTemplate,
                  source.windowID == info.id, source.ownerPID == info.pid,
                  source.pointSize == info.frame.size else { return nil }

            var fit: GlassFit?
            var initialDiffuse: BackdropSample?
            if !initialPlates.isEmpty && (visible != nil || cachedGlass != nil) {
                let calibrated = await Task.detached(priority: .userInitiated) { () -> (GlassFit.Resolution, BackdropSample?) in
                    GlassFit.resolveBest(isolated: source, visible: visible, plates: initialPlates,
                                         windowFrame: info.frame, cached: cachedGlass)
                }.value
                if !Task.isCancelled {
                    let (resolved, diffuse) = calibrated
                    if resolved.shouldCache, let fresh = resolved.fit {
                        capture.storeGlass(fresh, for: info)
                    } else if resolved.evictCache {
                        capture.evictGlass(for: info)
                    }
                    if let resolvedFit = resolved.fit, let diffuse {
                        fit = resolvedFit
                        initialDiffuse = diffuse
                    }
                }
            }
            guard !Task.isCancelled else { return nil }
            let result = PickupResult(frame: source, plates: initialPlates, visible: visible,
                                      glass: fit, initialDiffuse: initialDiffuse)
            self?.usableResult = result
            return result
        }
    }

    private static func waitForActivation(_ info: WindowInfo, vibrancyBeat: Bool = true) async {
        var raised = false
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid,
               !WindowLocator.needsRaise(info) {
                raised = true
                break
            }
            do { try await Task.sleep(nanoseconds: 2_000_000) } catch { return }
        }
        if raised && vibrancyBeat {
            // Allow one frame for active window vibrancy and shadow to engage.
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    /// Abort a stalled visible reference so isolated + plate can still start.
    func abandonReference() {
        guard readingVisible else { return }
        readingVisible = false
        referenceTask?.cancel()
    }

    func cancel() {
        task.cancel()
        referenceTask?.cancel()
        isolatedTask?.cancel()
        platesTask?.cancel()
        readingVisible = false
        usableResult = nil
    }
}

@MainActor
final class DragSession {
    enum Phase {
        /// The mouse is holding the window.
        case dragging
        /// Released (or effect in progress): the jelly settles at `origin`.
        case settling
        /// Real window moving directly to its final destination; waiting for the app to commit it.
        case restoring(deadline: CFTimeInterval)
        /// The real window has arrived: fading out the overlay's shadow, then removing overlay + plate atomically.
        case closing(ticksLeft: Int)
    }

    let window: WindowInfo
    var phase = Phase.dragging
    var mouseDown = true
    var axWindow: AXUIElement?
    var grabLocal: CGPoint
    var cursor: CGPoint
    /// Top-left corner of the rigid frame (where the window would be without deformation).
    var origin: CGPoint
    var deformer: WindowDeformer?
    let mover = CoalescingMover()
    var captureTask: Task<Void, Never>?
    var pending: WobblyModel?
    var pickup: WindowPickup?
    var simulationTime: Double?
    var composed = false
    var didPresent = false
    var releasedForNativeMovement = false

    func advance(to time: Double) {
        guard let old = simulationTime, time > old, let body = model ?? pending else { return }
        body.step(Float(min(1.0 / 15, time - old)))
        simulationTime = time
    }

    var measured = WobbleMeasurement()
    var live: LiveCapture?
    var initialWindowPixels: CGSize?
    var plates: [BackdropSample] = []
    var backdropFeeds: [BackdropFeed] = []
    var glassFit: GlassFit?
    var diffuseFeed: DiffuseFeed?
    var diffuseDisplayID: CGDirectDisplayID?
    var diffuseInitTask: Task<Void, Never>?
    var lastInput = CACurrentMediaTime()
    var releaseTime: Double?
    var screens = [CGRect]()
    var lastReal: CGPoint?
    var firstRequest: Double?

    func move(to point: CGPoint, target: CGPoint, settings: WobblySettings, time: Double) {
        guard mouseDown else { return }
        if measured.start == nil {
            measured.start = time
            simulationTime = time
            let size = window.frame.size
            let body = WobblyModel(size: SIMD2(Float(size.width), Float(size.height)),
                                   origin: SIMD2(origin), settings: settings)
            body.grab(at: SIMD2(cursor))
            pending = body
        }
        // Integrate all elapsed motion, including time spent waiting on the GPU
        // or a capture. The first mesh must never jump back to mouse-down.
        advance(to: time)
        cursor = point
        origin = target
        (model ?? pending)?.moveGrab(to: SIMD2(CGPoint(x: target.x + grabLocal.x, y: target.y + grabLocal.y)),
                                     origin: SIMD2(target))
        lastInput = CACurrentMediaTime()
    }

    func letGo(at point: CGPoint, target: CGPoint, settings: WobblySettings, time: Double) {
        guard mouseDown, measured.start != nil else { return }
        move(to: point, target: target, settings: settings, time: time)
        mouseDown = false
        releaseTime = time
        phase = .settling
        (model ?? pending)?.release(origin: SIMD2(origin))
    }

    func follow() {
        guard !composed, let axWindow, origin != lastReal else { return }
        guard releasedForNativeMovement || (pickup == nil && deformer == nil && captureTask == nil) else { return }
        if firstRequest == nil { firstRequest = CACurrentMediaTime() }
        lastReal = origin
        mover.move(axWindow, to: origin, pid: window.pid)
    }

    func stopFeeds() {
        diffuseInitTask?.cancel()
        diffuseInitTask = nil
        diffuseFeed = nil
        diffuseDisplayID = nil
        backdropFeeds.removeAll()
        plates.removeAll()
        live = nil
        glassFit = nil
    }

    /// The overlay draws the shadow while masking the stationary original window.
    var overlayShadow = false
    var startedOnTitleBar = false
    /// Mouse-less effects (maximize, resize): they create their deformer once the capture arrives.
    var makeEffect: ((CGSize) -> WindowDeformer)?
    var tiles: (x: Int, y: Int)?
    /// Shadow of the capture on screen: the native one, which depends on whether the window was active.
    var shadow: ShadowInsets?
    var physics = WobblySettings.realistic

    init(window: WindowInfo, cursor: CGPoint) {
        self.window = window
        self.cursor = cursor
        origin = window.frame.origin
        grabLocal = CGPoint(x: cursor.x - origin.x, y: cursor.y - origin.y)
    }

    var model: WobblyModel? { makeEffect == nil ? deformer as? WobblyModel : nil }
}

/// While dragging, the real window remains stationary at its origin and is masked
/// by a live backdrop plate drawn beneath the deforming live-captured mesh in the
/// same Metal pass. Once settled, the real window moves once directly to its
/// final destination and the composition clears atomically.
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
        let ax: AXUIElement
        let downEvent: CGEvent
    }

    /// Window under a click we let through, in case it turns out to be a resize.
    private struct ResizeWatch {
        let window: WindowInfo
        let point: CGPoint
    }

    private let settings: Settings
    private let renderer: MeshRenderer
    private let capture = WindowCapture()
    private var preparedTitle: AXBridge.TitleProbe?
    private var safetyTimer: Timer?
    private var watchGeneration = 0
    private var dragGeneration = 0
    private(set) var summary: String?
    private let windowObserver = WindowObserver()
    private var overlays: [OverlayWindow] = []
    private var session: DragSession?
    private var pendingClick: PendingClick?
    private var resizeWatch: ResizeWatch?
    private var displayLink: CADisplayLink?
    /// Polls the real window once during final restore (see `watchRealWindow`).
    private var watcher: DispatchSourceTimer?
    private var lastTick: CFTimeInterval = 0
    private var precapture: WindowPickup?
    private var hover: WindowPickup?
    private var hoverTicket = 0
    private var lastHover = -Double.infinity
    private var hoverDelay: DispatchWorkItem?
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
        windowObserver.onResize = { [weak self] element, pid in self?.windowResized(element, pid: pid) }
        windowObserver.onWindowCreated = { [weak self] in self?.refreshCaptureContent() }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(refreshCaptureContent), name: name, object: nil)
        }
    }

    @objc private func interrupted() { cancelAll() }

    private func prepareOverlays() {
        guard overlays.isEmpty else { return }
        overlays = NSScreen.screens.compactMap { OverlayWindow(screen: $0, renderer: renderer) }
        overlays.forEach { $0.warmUp() }
    }

    private func overlayWindowIDs() -> Set<CGWindowID> {
        Set(overlays.compactMap(\.windowID))
    }

    func warmUp() {
        prepareOverlays()
        Task { await capture.warmUp() }
        windowObserver.start()
    }

    /// Keeps the capture's window list current so a drag never has to wait for it. Skipped mid-gesture:
    /// raising the grabbed window activates its app, and the refresh would compete with that capture.
    @objc private func refreshCaptureContent() {
        clearHover()
        guard session == nil, pendingClick == nil else { return }
        Task { await capture.refreshContent() }
    }

    /// Returns true if the event should be swallowed.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker { return false }
        switch type {
        case .mouseMoved:
            prepareHover(event)
            return false
        case .leftMouseDown:
            hoverTicket &+= 1
            if pendingClick != nil || session?.mouseDown == true { cancelAll() }
            let windows = WindowList()
            let consumed = mouseDown(event, windows: windows)
            clearHover()
            resizeWatch = consumed ? nil : watchForResize(at: event.location, windows: windows)
            return consumed
        case .leftMouseDragged:
            let stamp = Double(event.timestamp) * 1.0e-9
            let now = CACurrentMediaTime()
            return mouseDragged(to: event.location, time: stamp > 0 && stamp <= now && now - stamp < 1 ? stamp : now)
        case .leftMouseUp:
            let consumed = mouseUp(event)
            if !consumed { checkForResize(endingAt: event.location) }
            return consumed
        case .flagsChanged:
            if settings.enabled, settings.titleBarDrag, session == nil, pendingClick == nil,
               WindowHandoff.isLayoutChord(event.flags), WindowHandoff.permitsTitleDrag(event.flags),
               let info = WindowLocator.window(at: event.location),
               WindowHandoff.isCandidate(event.location, in: info.frame) {
                preparedTitle = AXBridge.TitleProbe(info, at: event.location)
            }
            return false
        case .keyDown:
            if WindowHandoff.isLayoutCommand(event.flags, keyCode: event.getIntegerValueField(.keyboardEventKeycode)) {
                cancelAll()
            }
            return false
        default:
            return false
        }
    }

    /// Ends any running animation and leaves the real window where it belongs.
    func cancelAll(flush: Bool = false) {
        clearHover()
        preparedTitle = nil
        pendingClick = nil
        resizeWatch = nil
        precapture?.cancel()
        overlays.forEach { $0.releaseReservation() }
        precapture = nil
        pendingZoom = nil
        zoomTimer?.invalidate()
        zoomTimer = nil
        stopSafety()
        if let session {
            if session.measured.deformed == 0 && session.measured.failureStage == .none {
                session.measured.failureStage = .cancelled
            }
            finishImmediately(session, flush: flush)
        }
    }

    // MARK: - Mouse

    private func mouseDown(_ event: CGEvent, windows: WindowList) -> Bool {
        guard settings.enabled else { return false }
        let point = event.location
        let usesModifier = settings.modifier.matches(event.flags)
        let plainClick = WindowHandoff.permitsTitleDrag(event.flags)
        defer { preparedTitle = nil }
        guard usesModifier || (settings.titleBarDrag && plainClick) else { return false }

        if let current = session {
            let frame = CGRect(origin: current.origin, size: current.window.frame.size)
            // Grabbing the window again while it is still wobbling: keep using the same mesh
            // and momentum with no snap jump.
            if case .settling = current.phase, let model = current.model, current.composed {
                let inTitleBar = current.startedOnTitleBar &&
                    abs(point.x - frame.minX - current.grabLocal.x) <= 5 &&
                    abs(point.y - frame.minY - current.grabLocal.y) <= 5
                if frame.contains(point) && (usesModifier || inTitleBar) {
                    current.phase = .dragging
                    current.releaseTime = nil
                    current.lastInput = CACurrentMediaTime()
                    current.mouseDown = true
                    current.cursor = point
                    current.grabLocal = CGPoint(x: point.x - current.origin.x, y: point.y - current.origin.y)
                    model.grab(at: SIMD2(point))
                    return true
                }
            }
            // If the click lands where the settling window appears, finalize it now so it gets the click.
            if frame.contains(point) { finishImmediately(current) }
        }

        guard let info = WindowLocator.mouseTarget(event, in: windows) else { return false }
        if usesModifier {
            guard let ax = AXBridge.shortcutCandidate(info, at: point) else { return false }
            beginSession(info, at: point, ax: ax, title: false)
            prefetch(info)
            return true
        }

        // Without the shortcut: only the draggable area of the title bar, away from the resize edges.
        // The click is held back until we see whether the mouse moves; if it doesn't, it is replayed untouched.
        let local = CGPoint(x: point.x - info.frame.minX, y: point.y - info.frame.minY)
        guard local.y >= Self.resizeBorder, local.y <= 120,
              local.x >= Self.resizeBorder, info.frame.width - local.x >= Self.resizeBorder else { return false }
        guard let ax = AXBridge.titleBarCandidate(info, at: point, prepared: preparedTitle),
              let downEvent = event.copy() else { return false }
        prefetch(info)
        pendingClick = PendingClick(window: info, point: point, ax: ax, downEvent: downEvent)
        startSafety()
        return true
    }

    private func mouseDragged(to point: CGPoint, time: Double) -> Bool {
        if let pending = pendingClick {
            guard hypot(point.x - pending.point.x, point.y - pending.point.y) >= 1 else { return true }
            pendingClick = nil
            beginSession(pending.window, at: pending.point, ax: pending.ax, title: true)
        }
        guard let session, session.mouseDown else { return false }
        let first = session.measured.start == nil
        session.move(to: point, target: WindowHandoff.dragOrigin(cursor: point, grip: session.grabLocal), settings: session.physics, time: time)
        if first {
            let info = session.window
            let background = NSWorkspace.shared.frontmostApplication?.processIdentifier != info.pid
            if background, let ax = session.axWindow {
                AXBridge.queue(for: info.pid).async { AXBridge.raise(ax, pid: info.pid) }
                precapture?.cancel()
                precapture = WindowPickup(info, capture: capture, shadow: settings.shadow, activating: true,
                                          overlayIDs: overlayWindowIDs())
            } else if let ax = session.axWindow, precapture?.usedPrediction != true, WindowLocator.needsRaise(info) {
                AXBridge.queue(for: info.pid).async { AXBridge.raise(ax, pid: info.pid) }
                precapture?.cancel()
                precapture = WindowPickup(info, capture: capture, shadow: settings.shadow, activating: true,
                                          overlayIDs: overlayWindowIDs())
            }
            startCapture(for: session)
            // Never let a stalled VisibleWindow reference block startup, and if
            // capture + plate fail to arrive at all, release cleanly to native AX.
            if let sample = session.pickup, session.deformer == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self, weak session, weak sample] in
                    guard let self, let session, self.session === session,
                          let sample, session.pickup === sample, session.deformer == nil else { return }
                    sample.abandonReference()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(280)) { [weak self, weak session, weak sample] in
                    guard let self, let session, self.session === session,
                          let sample, session.pickup === sample, session.deformer == nil else { return }
                    sample.cancel()
                    session.captureTask?.cancel()
                    session.captureTask = nil
                    if session.measured.failureStage == .none { session.measured.failureStage = .captureFailed }
                    session.releasedForNativeMovement = true
                    session.follow()
                }
            }
        }
        if session.deformer == nil { session.follow() }
        return true
    }

    private func mouseUp(_ event: CGEvent) -> Bool {
        if let pending = pendingClick {
            pendingClick = nil
            precapture?.cancel()
            overlays.forEach { $0.releaseReservation() }
            precapture = nil
            if session == nil { stopSafety() }
            replayClick(down: pending.downEvent, up: event)
            return true
        }
        guard let session, session.mouseDown else { return false }
        release(session, at: event.location)
        return true
    }

    private func release(_ session: DragSession, at point: CGPoint) {
        guard session.measured.start != nil else {
            precapture?.cancel()
            precapture = nil
            tearDown()
            return
        }
        session.letGo(at: point, target: finalOrigin(for: session, cursor: point), settings: session.physics, time: CACurrentMediaTime())
        session.follow()
        if session.deformer == nil && session.captureTask == nil { tearDown() }
    }

    /// Replays mouse down and up in order; the original `clickState` preserves double clicks.
    private func replayClick(down: CGEvent, up: CGEvent) {
        guard let up = up.copy() else { return }
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
            event.post(tap: .cgSessionEventTap)
        }
    }

    private func clearHover() {
        hoverTicket &+= 1
        hoverDelay?.cancel()
        hoverDelay = nil
        hover?.cancel()
        hover = nil
    }

    /// A single, short-lived, in-memory sample after a title-bar hover.
    /// No polling, continuous stream or recording. Never look through a
    /// covering window. Always revalidate identity and geometry on click.
    private func prepareHover(_ event: CGEvent) {
        guard session == nil, pendingClick == nil, precapture == nil,
              settings.enabled, settings.titleBarDrag,
              WindowHandoff.permitsTitleDrag(event.flags) else { clearHover(); return }
        if let hover {
            if WindowHandoff.inPickupStrip(event.location, frame: hover.window.frame) { return }
            clearHover()
        }
        guard CACurrentMediaTime() - lastHover > 0.68 else { return }
        schedulePickup(after: 19)
    }

    /// The event tap need not expose the receiving window ID on mouseMoved.
    /// Resolve it from a single live stack query once the pointer slows down.
    private func schedulePickup(after delay: Int, expected: WindowInfo? = nil) {
        hoverDelay?.cancel()
        hoverTicket &+= 1
        let ticket = hoverTicket
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.hoverTicket == ticket, self.session == nil, self.pendingClick == nil,
                  self.settings.enabled, self.settings.titleBarDrag,
                  self.hover == nil, self.precapture == nil, !CGEventSource.buttonState(.combinedSessionState, button: .left),
                  let point = CGEvent(source: nil)?.location, let info = WindowLocator.window(at: point),
                  WindowHandoff.inPickupStrip(point, frame: info.frame),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid,
                  self.capture.canReferenceIfActive(info) else { return }
            if let expected, expected.id != info.id || expected.pid != info.pid { return }
            AXBridge.queue(for: info.pid).async { [weak self] in
                guard AXBridge.titleBarWindow(info, at: point) != nil else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hoverTicket == ticket, self.session == nil, self.pendingClick == nil,
                          self.hover == nil, self.precapture == nil, self.settings.enabled, self.settings.titleBarDrag,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid,
                          let current = CGEvent(source: nil)?.location, hypot(current.x - point.x, current.y - point.y) < 14,
                          WindowHandoff.inPickupStrip(current, frame: info.frame),
                          WindowLocator.frame(of: info.id) == info.frame else { return }
                    let sample = WindowPickup(info, capture: self.capture, shadow: self.settings.shadow,
                                              overlayIDs: self.overlayWindowIDs())
                    self.lastHover = CACurrentMediaTime()
                    self.hover = sample
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(660)) { [weak self, weak sample] in
                        guard let self, let sample, self.hover === sample else { return }
                        self.clearHover()
                    }
                }
            }
        }
        hoverDelay = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: item)
    }

    private func prefetch(_ info: WindowInfo) {
        precapture?.cancel()
        let early: WindowPickup
        if let hover, WindowHandoff.matchesPrediction(hover.window, info, age: CACurrentMediaTime() - hover.startedAt),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid {
            self.hover = nil
            early = hover
            early.usedPrediction = true
        } else {
            early = WindowPickup(info, capture: capture, shadow: settings.shadow, overlayIDs: overlayWindowIDs())
        }
        precapture = early
        // Run the window ordering outside the event tap callback.
        Task { [weak self, weak early] in
            guard let self, let early,
                  self.precapture === early || self.session?.pickup === early else { return }
            self.prepareOverlays()
            self.overlays.first { $0.screenRect.intersects(info.frame) }?.warmUp(reserve: true)
        }
        // A held click must not retain a stale capture indefinitely.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak early] in
            guard let self, let early, self.precapture === early else { return }
            early.cancel()
            self.precapture = nil
            self.overlays.forEach { $0.releaseReservation() }
        }
    }

    private func beginSession(_ info: WindowInfo, at point: CGPoint, ax: AXUIElement, title: Bool) {
        if let previous = session { finishImmediately(previous, wait: false) }
        let session = DragSession(window: info, cursor: point)
        session.startedOnTitleBar = title
        session.physics = settings.physics
        session.axWindow = ax
        session.screens = NSScreen.screens.map { DiffuseFeed.usableBounds(for: $0) }
        self.session = session
        dragGeneration &+= 1
        startSafety()
    }

    private func finalOrigin(for session: DragSession, cursor: CGPoint) -> CGPoint {
        var origin = WindowHandoff.dragOrigin(cursor: cursor, grip: session.grabLocal)
        if let screen = NSScreen.containing(cgPoint: cursor) {
            let top = max(screen.cgVisibleFrame.minY, screen.cgFrame.minY + screen.safeAreaInsets.top)
            origin.y = max(origin.y, top)
        }
        return WindowHandoff.safeOrigin(CGRect(origin: origin, size: session.window.frame.size),
                                        cursor: cursor, screens: session.screens)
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
        guard settings.enabled, session == nil, pendingClick == nil, AXBridge.windowID(of: axWindow) == info.id else { return }
        let session = DragSession(window: info, cursor: CGPoint(x: info.frame.midX, y: info.frame.midY))
        session.mouseDown = false
        session.phase = .settling
        session.axWindow = axWindow
        session.makeEffect = make
        session.releaseTime = CACurrentMediaTime()
        session.screens = NSScreen.screens.map { DiffuseFeed.usableBounds(for: $0) }
        startSafety()
        session.tiles = tiles
        self.session = session
        startCapture(for: session)
    }

    // MARK: - Capture, Plate Masking, Live Feeds & Dynamic Glass

    private func startCapture(for session: DragSession) {
        let early = precapture
        precapture = nil
        let info = session.window
        let useShadow = settings.shadow
        if let early, early.windowID == info.id, early.window.frame == info.frame,
           CACurrentMediaTime() - early.startedAt < 0.76 {
            session.pickup = early
        } else {
            early?.cancel()
            session.pickup = WindowPickup(info, capture: capture, shadow: useShadow, overlayIDs: overlayWindowIDs())
        }
        if let prepared = session.pickup?.usableResult,
           prepared.frame.pointSize == info.frame.size,
           prepared.frame.windowID == info.id,
           prepared.frame.ownerPID == info.pid,
           !prepared.plates.isEmpty {
            attach(prepared, to: session)
            return
        }
        session.captureTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            defer { session.captureTask = nil }
            let result = await session.pickup?.task.value
            guard !Task.isCancelled, self.session === session else { return }
            guard let result,
                  !result.frame.isTemplate,
                  result.frame.windowID == info.id,
                  result.frame.ownerPID == info.pid,
                  result.frame.pointSize == info.frame.size else {
                self.abortBeforeAttach(session, stage: .captureFailed)
                return
            }
            guard !result.plates.isEmpty else {
                // Never present an unmasked moving mesh over a stationary original.
                self.abortBeforeAttach(session, stage: .backdropUnavailable)
                return
            }
            guard let actual = WindowLocator.frame(of: info.id),
                  WindowHandoff.sameSize(actual, info.frame),
                  !WindowHandoff.hasMoved(from: info.frame, to: actual) else {
                self.abortBeforeAttach(session, stage: .windowChangedBeforeAttach)
                return
            }
            self.attach(result, to: session)
        }
    }

    private func abortBeforeAttach(_ session: DragSession, stage: DragFailureStage) {
        guard self.session === session else { return }
        if session.measured.failureStage == .none { session.measured.failureStage = stage }
        overlays.forEach { $0.releaseReservation() }
        session.pickup?.abandonReference()
        session.releasedForNativeMovement = true
        session.follow()
        if !session.mouseDown { tearDown() }
    }

    private func startDiffuse(for session: DragSession, near point: CGPoint) {
        guard let fit = session.glassFit else { return }
        let screen = NSScreen.containing(cgPoint: point) ??
            NSScreen.screens.first { $0.cgFrame.intersects(session.window.frame) }
        guard let screen,
              let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              displayID != 0 else { return }
        guard session.diffuseDisplayID != displayID else { return }
        let bounds = DiffuseFeed.usableBounds(for: screen)
        guard !bounds.isEmpty else { return }

        session.diffuseInitTask?.cancel()
        session.diffuseInitTask = nil
        session.diffuseFeed = nil
        session.diffuseDisplayID = displayID

        let info = session.window
        let blur = fit.blur
        session.diffuseFeed = capture.diffuse(for: info, bounds: bounds, blur: blur)
        session.diffuseInitTask = Task { [weak self, weak session] in
            guard let self, let session,
                  let sample = await self.capture.captureDiffuse(for: info, bounds: bounds, blur: blur),
                  !Task.isCancelled, self.session === session,
                  session.diffuseDisplayID == displayID, session.composed else { return }
            if session.measured.diffuseFrames == 0 {
                self.renderer.updateBackground(sample)
                session.measured.diffuseFrames += 1
            }
        }
    }

    private func attach(_ result: PickupResult, to session: DragSession) {
        guard self.session === session, session.deformer == nil else { return }
        let frame = result.frame
        guard let deformer = session.makeEffect?(frame.pointSize) ?? session.pending else { return }
        prepareOverlays()
        guard !overlays.isEmpty else {
            abortBeforeAttach(session, stage: .overlayUnavailable)
            return
        }
        guard renderer.setFrame(frame), renderer.setPlates(result.plates) else {
            renderer.clearScene()
            abortBeforeAttach(session, stage: .rendererAttachFailed)
            return
        }

        session.advance(to: CACurrentMediaTime())
        session.pending = nil
        session.deformer = deformer
        session.shadow = frame.shadow
        session.initialWindowPixels = frame.windowRect.size
        session.plates = result.plates
        session.measured.ready = CACurrentMediaTime()
        session.measured.plateMasked = true
        session.measured.plateFrames = result.plates.count
        session.releasedForNativeMovement = false
        session.mover.cancelPending()
        session.measured.translucent = frame.translucentPercent
        session.measured.alternate = frame.displayBound
        session.measured.shadow = frame.shadow != ShadowInsets()
        session.measured.referenceRequested = session.pickup?.requesting == true

        if let fit = result.glass, let initialDiffuse = result.initialDiffuse,
           renderer.setGlass(fit, background: initialDiffuse) {
            session.glassFit = fit
            session.measured.estimatedMaterial = fit.coverage * 100
        }

        // The backdrop plate masks the stationary original window and its shadow,
        // so the deforming mesh draws its native shadow from frame 1.
        session.overlayShadow = true
        renderer.shadowOpacity = 1
        renderer.onPresented = { [weak self, weak session] timestamp, warp, rect in
            guard let self, let session, self.session === session, session.composed,
                  self.overlays.contains(where: { $0.isVisible && $0.screenRect == rect }) else { return }
            session.measured.record(timestamp, warp: warp)
            session.didPresent = true
        }

        updateScene(session, deformer)
        guard renderer.hasScene, renderer.hasPlate,
              overlays.contains(where: { $0.screenRect.intersects(renderer.sceneBounds) }) else {
            fallBack(session, stage: .overlayUnavailable)
            return
        }

        session.composed = true
        overlays.filter { !$0.screenRect.intersects(renderer.sceneBounds) }.forEach { $0.releaseReservation() }
        startDisplayLink(near: session.cursor)
        overlays.forEach { $0.render() }

        // Start live SCStreams right after the first wobbly frame is submitted
        // so synchronous XPC stream setup never delays firstFrameMS, and cap at
        // 2 concurrent streams on the display (3+ forces ProMotion down to 60 Hz).
        let plateBounds = result.plates.map(\.bounds)
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session, self.session === session, session.composed else { return }
            if case .restoring = session.phase { return }
            if case .closing = session.phase { return }
            if session.makeEffect == nil && self.settings.captureMode != .snapshot {
                session.live = self.capture.liveCapture(for: session.window, frame: frame, mode: self.settings.captureMode,
                                                        overlayIDs: self.overlayWindowIDs())
            }
            if session.glassFit != nil {
                self.startDiffuse(for: session, near: session.cursor)
                if session.live == nil {
                    session.backdropFeeds = self.capture.backdropFeeds(for: session.window, bounds: plateBounds)
                }
            } else {
                session.backdropFeeds = self.capture.backdropFeeds(for: session.window, bounds: plateBounds)
            }
        }
    }

    private func updateScene(_ session: DragSession, _ deformer: WindowDeformer) {
        let tiles = session.tiles ?? (settings.tilesX, settings.tilesY)
        renderer.update(from: deformer, tilesX: tiles.x, tilesY: tiles.y,
                        grip: session.makeEffect == nil ? session.grabLocal : nil)
    }

    private func pollLiveFeeds(_ session: DragSession) {
        if let frame = session.live?.take(),
           !frame.isTemplate,
           frame.windowID == session.window.id,
           frame.ownerPID == session.window.pid,
           frame.pointSize == session.window.frame.size,
           frame.windowRect.size == session.initialWindowPixels,
           renderer.setLiveBody(frame) {
            session.measured.liveFrames += 1
        }
        for feed in session.backdropFeeds {
            if let sample = feed.take() {
                if let idx = session.plates.firstIndex(where: { $0.bounds == sample.bounds }) {
                    session.plates[idx] = sample
                } else {
                    session.plates.append(sample)
                }
                if renderer.upsertPlate(sample) {
                    session.measured.plateFrames += 1
                }
            }
        }
        if session.glassFit != nil {
            let meshCenter = CGPoint(x: session.origin.x + session.window.frame.width * 0.5,
                                     y: session.origin.y + session.window.frame.height * 0.5)
            startDiffuse(for: session, near: NSScreen.containing(cgPoint: session.cursor) != nil ? session.cursor : meshCenter)
            if let bg = session.diffuseFeed?.take() {
                session.diffuseInitTask?.cancel()
                session.diffuseInitTask = nil
                renderer.updateBackground(bg)
                session.measured.diffuseFrames += 1
            }
        }
    }

    // MARK: - Animation

    @objc private func tick(_ link: CADisplayLink) {
        guard displayLink === link else { return }
        let now = CACurrentMediaTime()
        let dt = min(1.0 / 15, max(0, now - lastTick))
        lastTick = now

        guard let session, let deformer = session.deformer else {
            stopDisplayLink()
            return
        }

        switch session.phase {
        case .dragging, .settling:
            pollLiveFeeds(session)
            if session.makeEffect == nil { session.advance(to: now) }
            else { deformer.step(Float(dt)) }
            if !session.didPresent, now - (session.measured.ready ?? now) > 0.25 {
                fallBack(session, stage: .presentTimeout)
                return
            }
            if case .settling = session.phase, deformer.isSettled && session.didPresent {
                deformer.snapToRest()
                beginRestore(session)
            }
        case .restoring(let deadline):
            pollLiveFeeds(session)
            // Normally the watcher started in `beginRestore` gets here first, as soon as the window arrives.
            if now > deadline { realWindowRestored(session) }
        case .closing(let ticksLeft):
            if ticksLeft == 1 {
                renderer.clearScene()
            } else if ticksLeft <= 0 {
                tearDown()
                return
            }
            session.phase = .closing(ticksLeft: ticksLeft - 1)
        }

        renderer.shadowOpacity = session.overlayShadow ? 1 : 0
        if renderer.hasScene { updateScene(session, deformer) }
        overlays.forEach { $0.render() }
    }

    private func fallBack(_ session: DragSession, stage: DragFailureStage) {
        guard self.session === session else { return }
        if session.measured.failureStage == .none { session.measured.failureStage = stage }
        session.pickup?.cancel()
        session.stopFeeds()
        session.composed = false
        session.releasedForNativeMovement = true
        session.lastReal = nil
        session.deformer = nil
        clearOverlays()
        session.follow()
        if !session.mouseDown { tearDown() }
    }

    private func beginRestore(_ session: DragSession) {
        session.mover.cancelPending()
        // Stop live display-cropped capture before the real window leaves its
        // stationary frame so liveBody never reads empty/shifted pixels.
        session.live = nil
        session.phase = .restoring(deadline: CACurrentMediaTime() + 0.42)
        let target = session.origin
        let moved = hypot(target.x - session.window.frame.origin.x, target.y - session.window.frame.origin.y) >= 0.5
        guard moved, let ax = session.axWindow else {
            realWindowRestored(session)
            return
        }
        if session.firstRequest == nil { session.firstRequest = CACurrentMediaTime() }
        AXBridge.queue(for: session.window.pid).async { AXBridge.setPosition(ax, target) }
        let rest = CGRect(origin: target, size: session.window.frame.size)
        watchRealWindow(session, timeout: 0.4, until: { frame in
            frame.map { Self.offset($0, from: rest) <= 1 } ?? false
        }) { [weak self] in self?.realWindowRestored(session) }
    }

    private func realWindowRestored(_ session: DragSession) {
        guard self.session === session, case .restoring = session.phase else { return }
        // The window list can report the new AX origin slightly before scan-out.
        // Keep the aligned, shadowless body and plate across that beat, then clear
        // both atomically in the next frame.
        session.overlayShadow = false
        renderer.shadowOpacity = 0
        session.phase = .closing(ticksLeft: 2)
    }

    /// Polls every millisecond during final restore so shadow handoff and atomic
    /// overlay removal land in the same compositor frame as the real window move.
    private func watchRealWindow(_ session: DragSession, timeout: CFTimeInterval, until arrived: @escaping (CGRect?) -> Bool,
                                 then action: @escaping () -> Void) {
        watchGeneration &+= 1
        let token = watchGeneration
        watcher?.cancel()
        let start = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.session === session, self.watchGeneration == token else {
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
        guard let frame, let reference else { return 0 }
        return max(abs(frame.minX - reference.minX), abs(frame.minY - reference.minY))
    }

    private func finishImmediately(_ session: DragSession, wait: Bool = true, flush: Bool = false) {
        session.mover.cancelPending()
        if let ax = session.axWindow, session.measured.start != nil {
            let frame = CGRect(origin: session.origin, size: session.window.frame.size)
            let target = WindowHandoff.safeOrigin(frame, cursor: session.cursor, screens: NSScreen.screens.map(\.cgVisibleFrame))
            session.origin = target
            if hypot(target.x - session.window.frame.origin.x, target.y - session.window.frame.origin.y) >= 0.5 {
                let done = DispatchGroup()
                AXBridge.queue(for: session.window.pid).async(group: done) { AXBridge.setPosition(ax, target) }
                if wait { _ = done.wait(timeout: .now() + .milliseconds(flush ? 600 : 35)) }
            }
        }
        tearDown()
    }

    private func startSafety() {
        guard safetyTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSafety() }
        }
        RunLoop.main.add(timer, forMode: .common)
        safetyTimer = timer
    }

    private func stopSafety() {
        safetyTimer?.invalidate()
        safetyTimer = nil
    }

    private func checkSafety() {
        let pressed = CGEventSource.buttonState(.hidSystemState, button: .left)
        guard let session else {
            if pendingClick == nil || !pressed { cancelAll() }
            return
        }
        let now = CACurrentMediaTime()
        if let releaseTime = session.releaseTime, now - releaseTime > 3.5 {
            finishImmediately(session, wait: false)
        } else if session.mouseDown && !pressed && now - session.lastInput > 0.20 {
            release(session, at: session.cursor)
        } else if session.composed && (now - lastTick > 0.35 || (session.didPresent && now - (session.measured.last ?? now) > 0.45 && session.makeEffect == nil)) {
            fallBack(session, stage: .stallTimeout)
        }
    }

    private func tearDown() {
        if let session {
            session.captureTask?.cancel()
            session.measured.reference = session.pickup?.hadReference == true
            session.measured.referenceStage = session.pickup?.status ?? 0
            session.measured.visibleAt = session.pickup?.visibleAt
            session.measured.predicted = session.pickup?.usedPrediction == true
            session.measured.referenceRequested = session.pickup?.requesting == true
            session.pickup?.cancel()
            session.pickup = nil
            session.stopFeeds()
            if session.measured.start != nil {
                let current = dragGeneration
                let measure = session.measured
                let info = session.window
                let destination = session.origin
                let first = session.firstRequest
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(95)) { [weak self] in
                    guard let self, self.dragGeneration == current else { return }
                    let actual = WindowLocator.frame(of: info.id)
                    let error = actual.map { hypot($0.minX - destination.x, $0.minY - destination.y) } ?? -1
                    var report = measure.report
                    report["dropErrorPT"] = Double(error)
                    report["parked"] = 0
                    report["firstRequestMS"] = measure.milliseconds(first)
                    report["sizePreserved"] = actual.map { WindowHandoff.sameSize($0, info.frame) ? 1 : 0 } ?? -1
                    UserDefaults.standard.set(report, forKey: "lastDragMetrics")
                    self.summary = measure.summary
                }
            }
        }
        if pendingClick == nil { stopSafety() }
        let justRestored = session.flatMap { active -> WindowInfo? in
            guard case .closing = active.phase, active.startedOnTitleBar, active.didPresent,
                  !active.mouseDown, active.measured.start != nil else { return nil }
            return active.window
        }
        clearOverlays()
        session = nil
        if let justRestored, pendingClick == nil { schedulePickup(after: 12, expected: justRestored) }
    }

    private func clearOverlays() {
        watchGeneration &+= 1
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
        guard displayLink == nil else { return }
        let screen = NSScreen.containing(cgPoint: point) ?? NSScreen.screens.first
        guard let link = screen?.displayLink(target: self, selector: #selector(tick(_:))) else { return }
        let fps = Float(max(1, screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastTick = CACurrentMediaTime()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func screensChanged() {
        cancelAll()
        capture.clearGlassCache()
        overlays.forEach { $0.close() }
        overlays = []
        prepareOverlays()
        Task { await capture.refreshContent() }
    }
}

private extension SIMD2 where Scalar == Float {
    init(_ point: CGPoint) {
        self.init(Float(point.x), Float(point.y))
    }
}
