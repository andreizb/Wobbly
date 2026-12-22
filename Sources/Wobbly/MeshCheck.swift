// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreVideo
import MetalKit
import WobblyCore
import simd

/// Installer smoke test. Submit a synthetic window through the production
/// shader, mesh and drawable callback without touching any user's windows.
@MainActor
enum MeshCheck {
    static func run() -> Bool {
        if !NSApp.isRunning { NSApp.finishLaunching() }
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let renderer = MeshRenderer(), checkLiveComposition(renderer),
              let sample = makeSample(),
              renderer.setFrame(sample), renderer.hasAppearance else {
            print("Wobbly could not initialize the Metal mesh test.")
            return false
        }
        // Prove the same clear fence that arms a drag can complete on this
        // display. Never move a real user window in the installer.
        guard let surface = OverlayWindow(screen: screen, renderer: renderer) else { return false }
        var ready = false
        surface.readyForHandoff { ready = true }
        let deadline = CACurrentMediaTime() + 1
        while !ready && CACurrentMediaTime() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.006))
        }
        guard ready else { surface.close(); print("Wobbly clear surface failed."); return false }
        let native = screen.cgVisibleFrame
        let still = WobblyModel(size: SIMD2(240,130),
            origin: SIMD2(Float(native.midX-120),Float(native.midY-65)))
        var aligned = false
        renderer.onPresented = { _, warp, area in
            if area == surface.screenRect, warp < 0.01 { aligned = true }
        }
        renderer.shadowOpacity = 0
        renderer.update(from: still, tilesX: 3, tilesY: 3)
        surface.render()
        let visibleDeadline = CACurrentMediaTime() + 1
        var nextSubmit = CACurrentMediaTime() + 0.016
        while !aligned && CACurrentMediaTime() < visibleDeadline {
            if CACurrentMediaTime() >= nextSubmit {
                surface.render()
                nextSubmit = CACurrentMediaTime() + 0.016
            }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        renderer.clearScene()
        renderer.shadowOpacity = 1
        surface.close()
        guard aligned, renderer.setFrame(sample), renderer.hasAppearance else {
            print("No aligned image reached the display."); return false
        }
        print("Metal aligned cover presented before handoff.")
        let rect = CGRect(x: (screen.visibleFrame.midX - 230).rounded(),
                          y: (screen.visibleFrame.midY - 112).rounded(), width: 460, height: 224)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        let view = TransparentMeshView(frame: CGRect(origin: .zero, size: rect.size), device: renderer.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        // Only this synthetic panel is eligible for one-shot GPU readback.
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = WindowCapture.colorSpace
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        panel.contentView = view
        view.layer?.isOpaque = false
        let probe = Probe(renderer: renderer, view: view)
        view.delegate = probe
        defer {
            renderer.onPresented = nil
            renderer.inspectNextDrawable = nil
            view.delegate = nil
            panel.orderOut(nil)
            panel.close()
            renderer.clearScene()
        }
        panel.orderFrontRegardless()
        CATransaction.flush()
        return withExtendedLifetime(sample) { probe.play(on: screen) }
    }

    /// Draw directly into a premultiplied BGRA IOSurface. The first memory
    /// row becomes the top of the window in the mesh fragment shader.
    private static func makeSample() -> CapturedFrame? {
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 480, 260, kCVPixelFormatType_32BGRA, options as CFDictionary,
                                  &result) == kCVReturnSuccess, let buffer = result,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let pixels = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: pixels, width: 480, height: 260, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: WindowCapture.colorSpace, bitmapInfo: flags) else { return nil }
        ctx.scaleBy(x: 2, y: 2)
        ctx.clear(CGRect(x: 0, y: 0, width: 240, height: 130))
        let shape = CGPath(roundedRect: CGRect(x: 1.5, y: 1.5, width: 237, height: 127),
                           cornerWidth: 16.5, cornerHeight: 16.5, transform: nil)
        ctx.addPath(shape)
        ctx.setFillColor(red: 0.05, green: 0.10, blue: 0.19, alpha: 0.86)
        ctx.setStrokeColor(red: 0.80, green: 0.91, blue: 1, alpha: 1)
        ctx.setLineWidth(3)
        ctx.drawPath(using: .fillStroke)
        let lights = [NSColor.systemRed, .systemYellow, .systemGreen]
        for (index, color) in lights.enumerated() {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: 13 + index * 15, y: 12, width: 9, height: 9))
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.12)
        ctx.fill(CGRect(x: 1, y: 32, width: 238, height: 0.5))
        ctx.setLineCap(.round)
        ctx.setLineWidth(5)
        for row in 0..<3 {
            let y = CGFloat(60 + row * 20)
            ctx.setStrokeColor(red: 0.33, green: 0.88, blue: 1, alpha: 1 - CGFloat(row) * 0.21)
            ctx.move(to: CGPoint(x: 60, y: y))
            for segment in 0..<3 {
                let x = CGFloat(60 + segment * 40)
                ctx.addCurve(to: CGPoint(x: x + 40, y: y),
                             control1: CGPoint(x: x + 12, y: y - 17),
                             control2: CGPoint(x: x + 28, y: y + 17))
            }
            ctx.strokePath()
        }
        // An opaque blue-grey patch must pick up the reference's green
        // while keeping the original opacity. Surrounding glass stays native.
        ctx.setFillColor(red: 0.25, green: 0.30, blue: 0.42, alpha: 1)
        // Use the centre row for both CGContext (y up) and Metal (y down).
        // Verify the exact opaque input bytes before asking the GPU to correct it.
        ctx.fill(CGRect(x: 104, y: 55, width: 32, height: 20))
        ctx.flush()
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = pixels.assumingMemoryBound(to: UInt8.self)
        guard (126...134).allSatisfy({ y in
            (236...244).allSatisfy { x in bytes[y * stride + x * 4 + 3] == 255 }
        }) else { print("Opaque test patch missing from centre."); return nil }
        // A separate 20 x 16 pt patch centered at (80, 65) models a panel
        // whose isolated capture exposes alpha, while its visible capture
        // already includes the blurred background. Overwrite the wave here.
        // Both textures use the same top-down BGRA pixel coordinates.
        let glassX = 140..<180, glassY = 114..<146
        for y in glassY {
            for x in glassX {
                let pixel = y * stride + 4 * x
                bytes[pixel] = 62
                bytes[pixel + 1] = 40
                bytes[pixel + 2] = 22
                bytes[pixel + 3] = 128
            }
        }
        guard (126...134).allSatisfy({ y in
            (156...164).allSatisfy { x in bytes[y * stride + x * 4 + 3] == 128 }
        }) else { print("Translucent test patch missing."); return nil }
        var reference: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 480, 260, kCVPixelFormatType_32BGRA, options as CFDictionary,
                                  &reference) == kCVReturnSuccess, let map = reference,
              CVPixelBufferLockBaseAddress(map, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, []) }
        guard let data = CVPixelBufferGetBaseAddress(map)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let pitch = CVPixelBufferGetBytesPerRow(map)
        memset(data, 0, pitch * 260)
        // Opaque orange must replace the registered translucent patch.
        // If the original alpha leaks through, rear text will be visible.
        for y in glassY {
            for x in glassX {
                let pixel = y * pitch + 4 * x
                data[pixel + 1] = 128
                data[pixel + 2] = 255
                data[pixel + 3] = 255
            }
        }
        // Keep the opaque green reference over the opaque input as a control.
        for y in 110..<150 {
            for x in 208..<272 {
                let pixel = y * pitch + 4 * x
                data[pixel + 1] = 255
                data[pixel + 3] = 255
            }
        }
        return CapturedFrame(windowID: 0, pixelBuffer: buffer, pointSize: CGSize(width: 240, height: 130),
                             windowRect: CGRect(x: 0, y: 0, width: 480, height: 260),
                             shadow: ShadowInsets(), capturedAt: CACurrentMediaTime(), appearance: map)
    }

    /// One repeatable bent frame, independent of display timing. Its left
    /// and right edges move 40 pt at the top and 0 pt at the bottom.
    private final class BentFrame: WindowDeformer {
        let size = SIMD2<Float>(176, 96)
        let origin: SIMD2<Float>
        let isSettled = false
        init(_ viewport: CGRect) {
            origin = SIMD2(Float(viewport.minX) + 92, Float(viewport.minY) + 56)
        }
        func displacement(u: Float, v: Float) -> SIMD2<Float> { SIMD2(40 * (1-v) * (1-v), 0) }
        func step(_ dt: Float) {}
        func snapToRest() {}
    }

    private typealias BGRA = SIMD4<UInt8>

    private static func pixels(_ width: Int, _ height: Int, _ value: (Int, Int) -> BGRA) -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary,
                                  &result) == kCVReturnSuccess, let buffer = result,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: BGRA.self)
            for x in 0..<width { row[x] = value(x, y) }
        }
        return buffer
    }

    /// Read only synthetic, shared offscreen textures. Local coordinates in
    /// this test map 1:1 to pixels. The negative global origin catches a
    /// plate or backdrop mistakenly positioned relative to the primary screen.
    private static func checkLiveComposition(_ renderer: MeshRenderer) -> Bool {
        defer { renderer.clearScene() }
        let viewport = CGRect(x: -640, y: 152, width: 320, height: 192)
        let cover = CGRect(x: viewport.minX + 24, y: viewport.minY + 16, width: 144, height: 124)
        let mesh = BentFrame(viewport)
        let plate = BGRA(33, 75, 131, 255), opaque = BGRA(188, 156, 25, 255)
        let before = BGRA(77, 201, 49, 255), after = BGRA(41, 52, 213, 255)
        let glass = BGRA(60, 84, 108, 255)
        let key = ((Int(glass.z) >> 3) << 10) | ((Int(glass.y) >> 3) << 5) | (Int(glass.x) >> 3)
        func frame(_ live: BGRA) -> CapturedFrame? {
            guard let image = pixels(176, 96, { x, _ in
                if x < 44 { return live }
                return (58..<118).contains(x) ? glass : opaque
            }) else { return nil }
            let size = CGSize(width: 176, height: 96)
            return CapturedFrame(windowID: 0, pixelBuffer: image, pointSize: size,
                                 windowRect: CGRect(origin: .zero, size: size),
                                 shadow: ShadowInsets(), capturedAt: CACurrentMediaTime())
        }
        guard let original = frame(before), let revised = frame(after),
              let backing = pixels(144, 124, { _, _ in plate }),
              let first = pixels(320, 192, { _, _ in BGRA(20, 100, 188, 255) }),
              let second = pixels(320, 192, { _, _ in BGRA(212, 56, 28, 255) }),
              let lookup = pixels(256, 128, { x, y in
                  y * 256 + x == key ? BGRA(119, 133, 123, 128) : BGRA(128, 128, 128, 0)
              }) else { print("Metal composition test could not allocate its fixtures."); return false }
        let fit = GlassFit(lookup: lookup, coverage: 0.34)
        let background = BackdropSample(pixelBuffer: first, bounds: viewport)
        let changed = BackdropSample(pixelBuffer: second, bounds: viewport)
        guard renderer.setFrame(original), renderer.setPlate(BackdropSample(pixelBuffer: backing, bounds: cover)),
              renderer.setGlass(fit, background: background) else {
            print("Metal composition test failed to bind the plate, live source or glass lookup.")
            return false
        }
        renderer.update(from: mesh, tilesX: 16, tilesY: 12)

        func inspect(_ phase: String, _ live: BGRA, _ material: BGRA, plateVisible: Bool = true) -> Bool {
            guard let image = renderer.renderSynthetic(in: viewport), image.width == 320, image.height == 192,
                  image.pixelFormat == .bgra8Unorm, image.storageMode == .shared else {
                print("Metal offscreen composition failed during \(phase)."); return false
            }
            func pixel(_ x: Int, _ y: Int, _ expected: BGRA, tolerance: Int = 1) -> Bool {
                var actual = BGRA.zero
                withUnsafeMutableBytes(of: &actual) { bytes in
                    image.getBytes(bytes.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                }
                guard (0..<4).allSatisfy({ abs(Int(actual[$0]) - Int(expected[$0])) <= tolerance }) else {
                    print("Metal \(phase) BGRA at (\(x),\(y)) expected \(expected), got \(actual).")
                    return false
                }
                return true
            }
            let coverColor = plateVisible ? plate : .zero
            // Same X at two heights crosses opposite sides of the curved
            // silhouette. Overlap at (105,128) must show the live window.
            return pixel(32, 24, coverColor) && pixel(158, 24, coverColor) && pixel(32, 132, coverColor)
                && pixel(20, 40, .zero) && pixel(30, 14, .zero) && pixel(30, 144, .zero)
                && pixel(172, 30, .zero) && pixel(105, 68, coverColor) && pixel(105, 128, live)
                && pixel(286, 68, opaque) && pixel(286, 128, .zero) && pixel(250, 104, opaque)
                && pixel(190, 104, material, tolerance: 4)
        }
        // Expected bytes = live + (2 * encodedBias - 255) + background * 128/255.
        let initialGlass = BGRA(53, 145, 193, 255), changedGlass = BGRA(149, 123, 113, 255)
        guard inspect("pickup", before, initialGlass) else { return false }
        renderer.updateBackground(changed)
        guard inspect("background change", before, changedGlass) else { return false }
        guard renderer.setLiveBody(revised) else { print("Metal rejected the changed live body frame."); return false }
        renderer.update(from: mesh, tilesX: 16, tilesY: 12)
        guard inspect("live frame", after, changedGlass) else { return false }
        renderer.clearPlate()
        guard inspect("plate removal", after, changedGlass, plateVisible: false) else { return false }

        // Verify spatial mask separates a translucent panel from a same-color opaque panel.
        guard let mask = pixels(16, 8, { x, _ in x < 8 ? BGRA(255, 255, 255, 255) : BGRA(0, 0, 0, 0) }),
              let splitImage = pixels(176, 96, { _, _ in glass }) else {
            print("Metal spatial mask test could not allocate fixtures."); return false
        }
        let splitFrame = CapturedFrame(windowID: 0, pixelBuffer: splitImage, pointSize: CGSize(width: 176, height: 96),
                                       windowRect: CGRect(x: 0, y: 0, width: 176, height: 96),
                                       shadow: ShadowInsets(), capturedAt: CACurrentMediaTime())
        let maskedFit = GlassFit(lookup: lookup, coverage: 0.5, mask: mask)
        guard renderer.setFrame(splitFrame), renderer.setGlass(maskedFit, background: changed) else {
            print("Metal spatial mask test failed to bind."); return false
        }
        renderer.update(from: mesh, tilesX: 16, tilesY: 12)
        guard let maskedOut = renderer.renderSynthetic(in: viewport) else {
            print("Metal spatial mask offscreen render failed."); return false
        }
        func checkMasked(_ x: Int, _ y: Int, _ expected: BGRA, tol: Int = 4) -> Bool {
            var actual = BGRA.zero
            withUnsafeMutableBytes(of: &actual) { bytes in
                maskedOut.getBytes(bytes.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            }
            guard (0..<4).allSatisfy({ abs(Int(actual[$0]) - Int(expected[$0])) <= tol }) else {
                print("Metal spatial mask BGRA at (\(x),\(y)) expected \(expected), got \(actual).")
                return false
            }
            return true
        }
        // Left side (u ~ 0.25 -> x ~ 146, y = 104) is masked IN (glass); right side (u ~ 0.78 -> x ~ 240, y = 104) is masked OUT (opaque).
        guard checkMasked(146, 104, changedGlass), checkMasked(240, 104, glass) else { return false }

        print("Metal offscreen  plate=true bentOcclusion=true liveRefresh=true glassResponse=true spatialMask=true opaqueStable=true")
        return true
    }

    @MainActor
    private final class Probe: NSObject, MTKViewDelegate {
        let renderer: MeshRenderer
        let view: MTKView
        let viewport: CGRect
        let start = SIMD2<Float>(110, 47)
        let model: WobblyModel
        var grip: SIMD2<Float> { start + SIMD2(160, 12) }
        var previous: CFTimeInterval?
        var elapsed: Float = 0
        var settledAt: CFTimeInterval?
        var lastPresented: CFTimeInterval = 0
        var presented = 0
        var bent = 0
        var peakWarp: Float = 0
        var peakSpread: Float = 0
        var finished = false
        var pixelsVerified = false
        var nextCheck: Float = 0
        var checks = 0

        init(renderer: MeshRenderer, view: MTKView) {
            self.renderer = renderer
            self.view = view
            self.viewport = view.bounds
            self.model = WobblyModel(size: SIMD2(240, 130), origin: start, settings: .realistic)
            super.init()
            model.grab(at: grip)
        }

        func play(on screen: NSScreen) -> Bool {
            renderer.onPresented = { [weak self] time, warp, rect in
                guard let self, rect == self.viewport, time.isFinite, time > self.lastPresented,
                      warp.isFinite, self.view.window?.isVisible == true else { return }
                self.lastPresented = time
                self.presented += 1
                self.peakWarp = max(self.peakWarp, warp)
                if warp > 5 { self.bent += 1 }
                if let settled = self.settledAt, time >= settled, warp < 0.5 { self.finished = true }
            }
            let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
            defer { link.invalidate() }
            link.add(to: .main, forMode: .common)
            let deadline = CACurrentMediaTime() + 2.85
            while (!finished || !pixelsVerified) && CACurrentMediaTime() < deadline {
                autoreleasepool {
                    _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
                }
            }
            let peak = String(format: "%.1f", Double(peakWarp))
            let spread = String(format: "%.1f", Double(peakSpread))
            print("Wobbly Metal  presented=\(presented) bent=\(bent) peak=\(peak)pt spread=\(spread)pt settled=\(finished) alphaBorderAndAppearance=\(pixelsVerified)")
            return finished && pixelsVerified && presented >= 5 && bent >= 2 && peakWarp > 8 && peakSpread > 8
        }

        @objc private func tick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            let step = Float(min(1.0 / 15.0, max(0, now - (previous ?? now))))
            previous = now
            elapsed += step
            if elapsed < 0.52 {
                let t = elapsed / 0.52
                let delta = SIMD2<Float>(52 * sin(2 * .pi * t), -12 * sin(.pi * t))
                model.moveGrab(to: grip + delta, origin: start + delta)
            } else if model.isGrabbed {
                model.moveGrab(to: grip, origin: start)
                model.release(origin: start)
            }
            model.step(step)
            // Translation cancels out. A rigid moving rectangle has zero spread.
            let spread = model.displacement(u: 2.0 / 3.0, v: 0) - model.displacement(u: 2.0 / 3.0, v: 1)
            peakSpread = max(peakSpread, simd_length(spread))
            if model.isSettled && settledAt == nil {
                model.snapToRest()
                settledAt = now
            }
            renderer.update(from: model, tilesX: 18, tilesY: 14)
            if simd_length(spread) > 16 { inspectBentFrame() }
            view.draw()
            renderer.inspectNextDrawable = nil
        }

        /// Record positions for this exact mesh submission, never the later
        /// model state when Metal completes. These UVs are mesh vertices.
        private func inspectBentFrame() {
            guard !pixelsVerified, elapsed >= nextCheck, checks < 5 else { return }
            func point(_ column: Int, _ row: Int) -> SIMD2<Float> {
                model.point(u: Float(column) / 18, v: Float(row) / 14)
            }
            let upper = point(18, 3), lower = point(18, 11)
            // Two patches of the same right edge must be further apart in
            // X than their sample radii combined. A rigid rectangle fails.
            guard abs(upper.x - lower.x) > 12 else { return }
            checks += 1
            nextCheck = elapsed + 0.075
            let rows = [3, 5, 7, 9, 11]
            let columns = [3, 6, 9, 12, 15]
            let edges = [rows.map { point(0, $0) }, rows.map { point(18, $0) },
                         columns.map { point($0, 0) }, columns.map { point($0, 14) }]
            let fill = [5, 7, 9, 11].flatMap { row in [point(2, row), point(16, row)] }
            let inset = point(9, 7), glass = point(6, 7)
            let corners = [point(0, 0), point(18, 0), point(0, 14), point(18, 14)]
            renderer.inspectNextDrawable = { [weak self] buffer, width, height, pitch in
                guard let self, !self.pixelsVerified, width > 0, height > 0,
                      pitch >= width * 4, buffer.length >= pitch * height else { return }
                let sx = Float(width) / Float(self.viewport.width)
                let sy = Float(height) / Float(self.viewport.height)
                let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
                func matches(_ p: SIMD2<Float>, radius: Float, test: (UInt8, UInt8, UInt8, UInt8) -> Bool) -> Bool {
                    let x = Int(p.x * sx), y = Int(p.y * sy)
                    guard (0..<width).contains(x), (0..<height).contains(y) else { return false }
                    let rx = Int(ceil(radius * sx)), ry = Int(ceil(radius * sy))
                    for j in max(0, y - ry)...min(height - 1, y + ry) {
                        for i in max(0, x - rx)...min(width - 1, x + rx) {
                            let n = j * pitch + i * 4
                            if test(bytes[n], bytes[n+1], bytes[n+2], bytes[n+3]) { return true }
                        }
                    }
                    return false
                }
                // Opaque cyan-white stroke, dark translucent fill (0.86 * 255)
                // and clear corners. Count a short run along every edge to
                // tolerate single-pixel filtering and non-integer backing scales.
                func border(_ p: SIMD2<Float>) -> Bool {
                    matches(p, radius: 4) { b, g, r, a in
                        b >= 180 && g >= 160 && r >= 140 && a >= 240
                    }
                }
                let edgesOK = border(upper) && border(lower) && edges.allSatisfy { edge in
                    edge.filter { border($0) }.count >= 4
                }
                let alphaOK = fill.filter { p in
                    matches(p, radius: 0) { b, g, r, a in
                        a >= 210 && a <= 229 && b < 85 && g < 70 && r < 50
                    }
                }.count >= 7
                let clearOK = corners.allSatisfy { p in
                    matches(p, radius: 0) { _, _, _, a in a <= 5 }
                }
                let recovered = matches(inset, radius: 0) { b, g, r, a in
                    b <= 1 && g >= 254 && r <= 1 && a == 255
                }
                let materialOK = matches(glass, radius: 0) { b, g, r, a in
                    b <= 1 && g >= 127 && g <= 129 && r >= 254 && a == 255
                }
                let centerX = min(width - 1, max(0, Int(inset.x * sx)))
                let centerY = min(height - 1, max(0, Int(inset.y * sy)))
                let measuredAlpha = bytes[centerY * pitch + centerX * 4 + 3]
                print("Metal pixels  border=\(edgesOK) nativeAlpha=\(alphaOK) corners=\(clearOK) referenceGreen=\(recovered) materialOpaque=\(materialOK) centerAlpha=\(measuredAlpha) expected=255")
                self.pixelsVerified = edgesOK && alphaOK && clearOK && recovered && materialOK
            }
        }

        func draw(in view: MTKView) { renderer.draw(in: view, screenRect: viewport) }
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    }
}
