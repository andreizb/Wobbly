// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import MetalKit
import os

/// AppKit must not composite a solid backing below the premultiplied drawable.
final class TransparentMeshView: MTKView {
    override var isOpaque: Bool { false }
}

/// A borderless presentation surface may extend under the native menu bar.
/// Its normal floating level leaves the menu bar and Dock above it.
private final class MeshWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Transparent, click-through window where the "jelly" window is drawn.
@MainActor
final class OverlayWindow: NSObject, MTKViewDelegate {
    let screenRect: CGRect
    private let window: NSWindow
    private let view: MTKView
    private unowned let renderer: MeshRenderer
    private let topShadowGuard: CGFloat
    private var showingContent = false
    private var clearing = false
    private var priming = false
    private var reserved = false
    private var primed = false
    private var whenReady: (() -> Void)?
    private var requestedDraw = false
    private var sequence: UInt64 = 0
    private var acquiredDrawable = false
    // Metal releases a ticket on its callback thread. No main-queue round
    // trip is needed to submit the following display-link frame.
    private let flights = OSAllocatedUnfairLock(initialState: [UInt64: CFTimeInterval]())

    init?(screen: NSScreen, renderer: MeshRenderer) {
        self.renderer = renderer
        let bounds = screen.cgFrame
        let visible = screen.cgVisibleFrame.intersection(bounds)
        guard !visible.isEmpty else { return nil }
        // Keep any side or bottom Dock reservation. Use the complete display
        // height at the top so mesh geometry can move underneath the menu.
        let area = CGRect(x: visible.minX, y: bounds.minY, width: visible.width,
                          height: visible.maxY - bounds.minY)
        topShadowGuard = max(screen.safeAreaInsets.top, visible.minY - bounds.minY)
        screenRect = area
        let frame = CGRect(x: area.minX, y: screen.frame.maxY - (area.maxY - bounds.minY),
                           width: area.width, height: area.height)

        view = TransparentMeshView(frame: NSRect(origin: .zero, size: frame.size), device: renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = WindowCapture.colorSpace
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = true
        view.layer?.isOpaque = false
        if let layer = view.layer as? CAMetalLayer {
            // Sync drawables with ProMotion scanout without blocking the main
            // thread when all 3 drawables are occupied.
            layer.displaySyncEnabled = true
            layer.presentsWithTransaction = false
            layer.maximumDrawableCount = 3
            layer.allowsNextDrawableTimeout = false
        }

        window = MeshWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        // A single premultiplied surface composites directly over the
        // desktop. No separately animated blur or mask can trail the mesh.
        view.autoresizingMask = [.width, .height]
        window.contentView = view

        super.init()
        view.delegate = self
        view.layer?.isOpaque = false
        window.setFrame(frame, display: false)
    }

    var isVisible: Bool { showingContent && window.isVisible }
    var windowID: CGWindowID? {
        guard let id = CGWindowID(exactly: window.windowNumber), id != kCGNullWindowID else { return nil }
        return id
    }

    /// Submit a real transparent clear pass on the final-size surface. An
    /// offscreen-only draw can defer the first WindowServer presentation to
    /// the first drag. Never order an old scene in front to warm it up.
    func warmUp(reserve: Bool = false) {
        if reserve { reserved = true }
        guard !priming, !showingContent, !renderer.hasScene else { return }
        clearing = false
        priming = true
        primed = false
        view.layoutSubtreeIfNeeded()
        // A previous drag may still own the layer's front buffer. Stay
        // hidden until the GPU has actually completed the new clear.
        submitSurface()
        CATransaction.flush()
        let ticket = sequence
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(90)) { [weak self] in
            guard let self, self.priming, !self.reserved, ticket == self.sequence else { return }
            self.hide()
        }
    }

    /// Keep a completely clear surface over the real window while AX moves it.
    /// No snapshot or warped texture is drawn on top of a moving original.
    func readyForHandoff(_ action: @escaping () -> Void) {
        warmUp(reserve: true)
        if primed && window.isVisible {
            action()
        } else {
            whenReady = action
        }
    }

    func releaseReservation() {
        if priming { hide() }
        reserved = false
    }

    @discardableResult
    private func submitSurface() -> Bool {
        if drawCurrent() { return true }
        guard !window.isVisible else { return false }
        // Some MTKViews require an ordered window to vend their first
        // drawable. Order it invisibly, retry once, and reveal only later.
        window.alphaValue = 0
        window.orderFrontRegardless()
        return drawCurrent()
    }

    private func reveal() {
        guard !window.isVisible || window.alphaValue == 0 else { return }
        if !window.isVisible { window.orderFrontRegardless() }
        if window.alphaValue == 0 { window.alphaValue = 1 }
        CATransaction.flush()
    }

    @discardableResult
    private func drawCurrent() -> Bool {
        requestedDraw = true
        acquiredDrawable = false
        defer { requestedDraw = false }
        view.draw()
        return acquiredDrawable
    }

    func hide() {
        sequence &+= 1
        flights.withLock { $0.removeAll(keepingCapacity: true) }
        priming = false
        clearing = false
        reserved = false
        primed = false
        whenReady = nil
        showingContent = false
        if window.isVisible { window.orderOut(nil) }
        VisibleWindow.transparentOverlay(window, active: false)
    }

    func close() {
        hide()
        window.close()
    }

    func render() {
        let touches = renderer.hasScene && renderer.sceneBounds.intersects(screenRect)
        guard touches else {
            if showingContent {
                // Present one guaranteed transparent clear pass so the layer's
                // front buffer never retains a frame from the previous drag,
                // then hide once GPU work finishes.
                showingContent = false
                clearing = true
                if !drawCurrent() { hide() }
            }
            return
        }
        if !showingContent { VisibleWindow.transparentOverlay(window, active: false) }
        priming = false
        clearing = false
        reserved = false
        primed = false
        whenReady = nil
        showingContent = true

        // Allow up to 3 GPU-in-flight frames matching maximumDrawableCount so
        // 120 Hz ProMotion never drops ticks waiting for post-scanout callbacks.
        let now = CACurrentMediaTime()
        let available = flights.withLock { pending in
            if pending.count >= 3 {
                // WindowServer can cull an unpresented drawable on Space changes.
                pending = pending.filter { now - $0.value < 0.045 }
            }
            return pending.count < 3
        }
        guard available, submitSurface() else { return }
        reveal()
    }

    private func didClear(_ token: UInt64) {
        guard sequence == token, priming, !showingContent else { return }
        reveal()
        VisibleWindow.transparentOverlay(window, active: true)
        primed = true
        let action = whenReady
        whenReady = nil
        action?()
    }

    func draw(in view: MTKView) {
        guard requestedDraw, !acquiredDrawable, view.currentDrawable != nil else { return }
        acquiredDrawable = true
        sequence &+= 1
        let token = sequence
        if priming {
            renderer.draw(in: view, screenRect: screenRect, topShadowGuard: topShadowGuard, onClear: { [weak self] in
                self?.didClear(token)
            })
        } else if clearing {
            renderer.draw(in: view, screenRect: screenRect, topShadowGuard: topShadowGuard, onClear: { [weak self] in
                guard let self, self.sequence == token, self.clearing, !self.showingContent else { return }
                self.hide()
            })
        } else {
            let pending = flights
            let submitted = CACurrentMediaTime()
            pending.withLock { $0[token] = submitted }
            renderer.draw(in: view, screenRect: screenRect, topShadowGuard: topShadowGuard, onGPUComplete: {
                pending.withLock { _ = $0.removeValue(forKey: token) }
            })
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
}
