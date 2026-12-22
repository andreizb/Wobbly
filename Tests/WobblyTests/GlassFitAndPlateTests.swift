// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import XCTest
@testable import Wobbly

final class GlassFitAndPlateTests: XCTestCase {
    private typealias BGRA = SIMD4<UInt8>

    private func makeBuffer(_ w: Int, _ h: Int, _ fill: (Int, Int) -> BGRA) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &result), kCVReturnSuccess)
        let buffer = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<h {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: BGRA.self)
            for x in 0..<w { row[x] = fill(x, y) }
        }
        return buffer
    }

    private func readPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) throws -> BGRA {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        return base.advanced(by: y * stride).assumingMemoryBound(to: BGRA.self)[x]
    }

    private func variedBackground(_ w: Int, _ h: Int, bounds: CGRect) throws -> BackdropSample {
        let buf = try makeBuffer(w, h) { x, y in
            let r = UInt8(min(255, max(0, (x * 220) / max(1, w - 1) + 20)))
            let g = UInt8(min(255, max(0, (y * 210) / max(1, h - 1) + 25)))
            let b = UInt8(min(255, max(0, ((x + y) * 180) / max(1, w + h - 2) + 30)))
            return BGRA(b, g, r, 255)
        }
        return BackdropSample(pixelBuffer: buf, bounds: bounds)
    }

    func testOpaqueWindowLikeDockerAlwaysProducesNilGlassFit() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(64, 40, bounds: frame.insetBy(dx: -40, dy: -40))
        let isoBuf = try makeBuffer(320, 200) { x, y in
            if x < 90 { return BGRA(28, 20, 15, 255) }
            if y < 30 { return BGRA(113, 45, 25, 255) }
            return BGRA(37, 22, 20, 255)
        }
        // Allow +/-1 rounding difference just like real macOS P3 captures.
        let visBuf = try makeBuffer(320, 200) { x, y in
            if x < 90 { return BGRA(27, 19, 14, 255) }
            if y < 30 { return BGRA(113, 45, 24, 255) }
            return BGRA(36, 21, 19, 255)
        }
        let isolated = CapturedFrame(windowID: 1, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        XCTAssertNil(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
    }

    func testUniformBackgroundHasNoEvidenceAndProducesNil() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let flatBG = BackdropSample(pixelBuffer: try makeBuffer(40, 26) { _, _ in BGRA(40, 40, 40, 255) },
                                    bounds: frame)
        let isoBuf = try makeBuffer(320, 200) { _, _ in BGRA(52, 51, 51, 255) }
        let visBuf = try makeBuffer(320, 200) { _, _ in BGRA(36, 36, 36, 255) }
        let isolated = CapturedFrame(windowID: 1, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        XCTAssertNil(GlassFit.estimate(isolated: isolated, visible: visBuf, background: flatBG, windowFrame: frame))
    }

    func testTerminalStyleTranslucentBodyRecoveredWhileOpaqueTextAndChromeStayZero() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let glassBase = BGRA(52, 51, 51, 255)
        let chromeBase = BGRA(43, 41, 41, 255)
        let textColor = BGRA(248, 248, 248, 255)
        let t = 0.25
        let bias = (-24.0, -24.0, -24.0)

        let isoBuf = try makeBuffer(320, 200) { x, y in
            if y < 32 { return chromeBase }
            if (x % 24 == 10 || x % 24 == 11) && y % 18 == 8 { return textColor }
            return glassBase
        }
        let visBuf = try makeBuffer(320, 200) { x, y in
            if y < 32 { return chromeBase }
            if (x % 24 == 10 || x % 24 == 11) && y % 18 == 8 { return textColor }
            let bx = min(39, x * 40 / 320), by = min(25, y * 26 / 200)
            let b = try! readPixel(bg.pixelBuffer, x: bx, y: by)
            let pb = UInt8(min(255, max(0, (Double(glassBase.x) + bias.0 + t * Double(b.x)).rounded())))
            let pg = UInt8(min(255, max(0, (Double(glassBase.y) + bias.1 + t * Double(b.y)).rounded())))
            let pr = UInt8(min(255, max(0, (Double(glassBase.z) + bias.2 + t * Double(b.z)).rounded())))
            return BGRA(pb, pg, pr, 255)
        }
        let isolated = CapturedFrame(windowID: 2, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
        XCTAssertGreaterThan(fit.coverage, 0.5)
        XCTAssertNotNil(fit.mask)

        let glassKey = ((Int(glassBase.z) >> 3) << 10) | ((Int(glassBase.y) >> 3) << 5) | (Int(glassBase.x) >> 3)
        let chromeKey = ((Int(chromeBase.z) >> 3) << 10) | ((Int(chromeBase.y) >> 3) << 5) | (Int(chromeBase.x) >> 3)
        let textKey = ((Int(textColor.z) >> 3) << 10) | ((Int(textColor.y) >> 3) << 5) | (Int(textColor.x) >> 3)

        let glassEntry = try XCTUnwrap(fit.lookupEntry(forKey: glassKey))
        let chromeEntry = try XCTUnwrap(fit.lookupEntry(forKey: chromeKey))
        let textEntry = try XCTUnwrap(fit.lookupEntry(forKey: textKey))

        XCTAssertEqual(glassEntry.transmission, t, accuracy: 0.04)
        XCTAssertEqual(glassEntry.biasR, bias.2, accuracy: 2.0)
        XCTAssertEqual(chromeEntry.transmission, 0)
        XCTAssertEqual(textEntry.transmission, 0)
    }

    func testSameColorInTranslucentSidebarAndOpaquePaneUsesSpatialMask() throws {
        let frame = CGRect(x: 200, y: 120, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let sharedColor = BGRA(64, 64, 64, 255)
        let t = 0.30
        let bias = -30.0

        // Entire window has the exact same isolated color; ONLY left third (x < 120) is translucent.
        let isoBuf = try makeBuffer(320, 200) { _, _ in sharedColor }
        let visBuf = try makeBuffer(320, 200) { x, y in
            guard x < 120 else { return sharedColor }
            let bx = min(39, x * 40 / 320), by = min(25, y * 26 / 200)
            let b = try! readPixel(bg.pixelBuffer, x: bx, y: by)
            let pb = UInt8(min(255, max(0, (Double(sharedColor.x) + bias + t * Double(b.x)).rounded())))
            let pg = UInt8(min(255, max(0, (Double(sharedColor.y) + bias + t * Double(b.y)).rounded())))
            let pr = UInt8(min(255, max(0, (Double(sharedColor.z) + bias + t * Double(b.z)).rounded())))
            return BGRA(pb, pg, pr, 255)
        }
        let isolated = CapturedFrame(windowID: 3, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
        let mask = try XCTUnwrap(fit.mask)
        let mw = CVPixelBufferGetWidth(mask), mh = CVPixelBufferGetHeight(mask)

        // Left sidebar must be masked ON (255), right opaque pane must be masked OFF (0).
        let leftMask = try readPixel(mask, x: mw / 6, y: mh / 2)
        let rightMask = try readPixel(mask, x: mw * 3 / 4, y: mh / 2)
        XCTAssertEqual(leftMask.w, 255)
        XCTAssertEqual(rightMask.w, 0)

        let key = ((Int(sharedColor.z) >> 3) << 10) | ((Int(sharedColor.y) >> 3) << 5) | (Int(sharedColor.x) >> 3)
        let entry = try XCTUnwrap(fit.lookupEntry(forKey: key))
        XCTAssertEqual(entry.transmission, t, accuracy: 0.05)
    }

    func testSubtleDarkSidebarVibrancyIsRecoveredWhileOpaqueMainPaneStaysZero() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        // High-contrast top-dark / bottom-bright backdrop like real desktop contrast
        let bgBuf = try makeBuffer(40, 26) { _, y in
            y < 13 ? BGRA(16, 12, 10, 255) : BGRA(246, 244, 240, 255)
        }
        let bg = BackdropSample(pixelBuffer: bgBuf, bounds: frame)
        let sidebarColor = BGRA(34, 28, 34, 255)
        let chatColor = BGRA(18, 18, 18, 255)
        let t = 0.036
        let bias = -7.0

        let isoBuf = try makeBuffer(320, 200) { x, _ in x < 96 ? sidebarColor : chatColor }
        let visBuf = try makeBuffer(320, 200) { x, y in
            guard x < 96 else { return BGRA(17, 17, 17, 255) } // 1-level P3 rounding on opaque pane
            let bx = min(39, x * 40 / 320), by = min(25, y * 26 / 200)
            let b = try! readPixel(bgBuf, x: bx, y: by)
            let pb = UInt8(min(255, max(0, (Double(sidebarColor.x) + bias + t * Double(b.x)).rounded())))
            let pg = UInt8(min(255, max(0, (Double(sidebarColor.y) + bias + t * Double(b.y)).rounded())))
            let pr = UInt8(min(255, max(0, (Double(sidebarColor.z) + bias + t * Double(b.z)).rounded())))
            return BGRA(pb, pg, pr, 255)
        }
        let isolated = CapturedFrame(windowID: 6, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
        let mask = try XCTUnwrap(fit.mask)
        let mw = CVPixelBufferGetWidth(mask), mh = CVPixelBufferGetHeight(mask)
        XCTAssertEqual((try readPixel(mask, x: mw / 8, y: mh / 2)).w, 255)
        XCTAssertEqual((try readPixel(mask, x: mw * 3 / 4, y: mh / 2)).w, 0)

        let sidebarKey = ((Int(sidebarColor.z) >> 3) << 10) | ((Int(sidebarColor.y) >> 3) << 5) | (Int(sidebarColor.x) >> 3)
        let chatKey = ((Int(chatColor.z) >> 3) << 10) | ((Int(chatColor.y) >> 3) << 5) | (Int(chatColor.x) >> 3)
        let sEntry = try XCTUnwrap(fit.lookupEntry(forKey: sidebarKey))
        let cEntry = try XCTUnwrap(fit.lookupEntry(forKey: chatKey))
        XCTAssertEqual(sEntry.transmission, t, accuracy: 0.015)
        XCTAssertEqual(sEntry.biasR, bias, accuracy: 1.0)
        XCTAssertEqual(cEntry.transmission, 0)
    }

    func testUncorrelatedContentChangeIsRejected() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let isoBuf = try makeBuffer(320, 200) { _, _ in BGRA(50, 50, 50, 255) }
        // Visible image shows unrelated changing content (checkerboard) not correlated with bg.
        let visBuf = try makeBuffer(320, 200) { x, y in
            let v: UInt8 = ((x / 16 + y / 16) % 2 == 0) ? 20 : 180
            return BGRA(v, v, v, 255)
        }
        let isolated = CapturedFrame(windowID: 4, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        XCTAssertNil(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
    }

    func testTemplateFrameIsNeverCalibrated() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let isoBuf = try makeBuffer(320, 200) { _, _ in BGRA(0, 0, 0, 255) }
        let visBuf = try makeBuffer(320, 200) { _, _ in BGRA(100, 100, 100, 255) }
        let template = CapturedFrame(windowID: 5, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10, isTemplate: true)
        XCTAssertNil(GlassFit.estimate(isolated: template, visible: visBuf, background: bg, windowFrame: frame))
    }

    func testPlateBoundsRespectsNotchDockPixelAlignmentAndMultiDisplay() {
        let left = VisibleWindow.Display(id: 1,
                                         frame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
                                         usable: CGRect(x: -1440, y: 33, width: 1440, height: 791),
                                         scale: 2)
        let right = VisibleWindow.Display(id: 2,
                                          frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                                          usable: CGRect(x: 0, y: 38, width: 1728, height: 1003),
                                          scale: 2)

        // Single display near notch & Dock
        let nearTop = CGRect(x: 100.5, y: 40, width: 800, height: 980)
        let single = BackdropFeed.plateBounds(for: nearTop, displays: [left, right])
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].displayID, 2)
        XCTAssertGreaterThanOrEqual(single[0].bounds.minY, right.usable.minY)
        XCTAssertLessThanOrEqual(single[0].bounds.maxY, right.usable.maxY)
        XCTAssertTrue(single[0].bounds.contains(nearTop.intersection(right.usable)))
        XCTAssertTrue(nearTop.insetBy(dx: -100, dy: -100).contains(single[0].bounds))
        XCTAssertNotNil(Int(exactly: (single[0].bounds.minX - right.frame.minX) * right.scale))
        XCTAssertNotNil(Int(exactly: single[0].bounds.width * right.scale))

        // Spanning across both displays produces two pixel-aligned plates.
        let spanning = CGRect(x: -400, y: 120, width: 900, height: 500)
        let multi = BackdropFeed.plateBounds(for: spanning, displays: [left, right])
        XCTAssertEqual(multi.count, 2)
        XCTAssertEqual(Set(multi.map(\.displayID)), [1, 2])
        for item in multi {
            let d = item.displayID == 1 ? left : right
            XCTAssertTrue(d.usable.contains(item.bounds))
            XCTAssertTrue(item.bounds.contains(spanning.intersection(d.usable)))
            XCTAssertTrue(spanning.insetBy(dx: -100, dy: -100).contains(item.bounds))
        }
    }

    func testDiffuseFromPlatesProducesValidBlurredBackdrop() throws {
        let rect = CGRect(x: 100, y: 100, width: 320, height: 200)
        let buf = try makeBuffer(640, 400) { x, _ in
            x < 320 ? BGRA(20, 40, 220, 255) : BGRA(220, 200, 30, 255)
        }
        let sample = try XCTUnwrap(DiffuseFeed.fromPlates([BackdropSample(pixelBuffer: buf, bounds: rect)]))
        XCTAssertEqual(sample.bounds, rect)
        XCTAssertEqual(CVPixelBufferGetWidth(sample.pixelBuffer), 40)
        XCTAssertEqual(CVPixelBufferGetHeight(sample.pixelBuffer), 26)
        let leftPx = try readPixel(sample.pixelBuffer, x: 4, y: 13)
        let rightPx = try readPixel(sample.pixelBuffer, x: 36, y: 13)
        XCTAssertGreaterThan(leftPx.z, 180)
        XCTAssertGreaterThan(rightPx.x, 180)
    }

    func testBackdropOpaqueCheckAllowsSolidWhiteAndBlackButRejectsTransparentHoles() throws {
        let white = try makeBuffer(32, 32) { _, _ in BGRA(255, 255, 255, 255) }
        let black = try makeBuffer(32, 32) { _, _ in BGRA(0, 0, 0, 255) }
        let hole = try makeBuffer(32, 32) { x, y in
            (x == 17 && y == 13) ? BGRA(50, 50, 50, 254) : BGRA(50, 50, 50, 255)
        }
        XCTAssertTrue(BackdropFeed.isFullyOpaque(white, width: 32, height: 32))
        XCTAssertTrue(BackdropFeed.isFullyOpaque(black, width: 32, height: 32))
        XCTAssertFalse(BackdropFeed.isFullyOpaque(hole, width: 32, height: 32))
    }

    func testWobbleMeasurementNeverReportsSuccessWithoutDeformation() {
        var m = WobbleMeasurement()
        m.start = 5
        m.ready = 5.01
        m.plateMasked = true
        m.failureStage = .backdropUnavailable
        XCTAssertEqual(m.report["build"], 45)
        XCTAssertEqual(m.report["nativeFallback"], 1)
        XCTAssertEqual(m.report["failureStage"], Double(DragFailureStage.backdropUnavailable.rawValue))
        XCTAssertEqual(m.report["deformed"], 0)
        XCTAssertEqual(m.report["firstWarpMS"], -1)
    }

    func testCachedGlassFitValidatesOverUniformBackgroundAndEvictsIfOpaque() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let varied = try variedBackground(40, 26, bounds: frame)
        let glassBase = BGRA(52, 51, 51, 255)
        let t = 0.25
        let bias = -24.0
        let isoBuf = try makeBuffer(320, 200) { _, _ in glassBase }
        let visVaried = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(varied.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias + t * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias + t * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias + t * Double(b.z)).rounded()))),
                255
            )
        }
        let isolated = CapturedFrame(windowID: 20, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let first = GlassFit.resolve(isolated: isolated, visible: visVaried, background: varied,
                                     windowFrame: frame, cached: nil)
        let cached = try XCTUnwrap(first.fit)
        XCTAssertTrue(first.shouldCache)
        XCTAssertFalse(first.evictCache)

        // Drag 2 over a completely uniform dark background: estimate() alone returns nil,
        // but resolve() confirms the cached model against visible and preserves opacity.
        let flatBG = BackdropSample(pixelBuffer: try makeBuffer(40, 26) { _, _ in BGRA(20, 20, 20, 255) },
                                    bounds: frame)
        let visFlat = try makeBuffer(320, 200) { _, _ in
            BGRA(UInt8(52 - 24 + 5), UInt8(51 - 24 + 5), UInt8(51 - 24 + 5), 255)
        }
        XCTAssertNil(GlassFit.estimate(isolated: isolated, visible: visFlat, background: flatBG, windowFrame: frame))
        let second = GlassFit.resolve(isolated: isolated, visible: visFlat, background: flatBG,
                                      windowFrame: frame, cached: cached)
        XCTAssertNotNil(second.fit)
        XCTAssertFalse(second.evictCache)

        // Drag 3 after the user switches the window to fully opaque: must evict cached fit.
        let opaqueVis = try makeBuffer(320, 200) { _, _ in glassBase }
        let third = GlassFit.resolve(isolated: isolated, visible: opaqueVis, background: flatBG,
                                     windowFrame: frame, cached: cached)
        XCTAssertNil(third.fit)
        XCTAssertTrue(third.evictCache)
    }

    func testCachedGlassFitStaysLockedAcrossWeakBackgroundsAndRecalibratesOnOpacityChange() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let strongBG = try variedBackground(40, 26, bounds: frame)
        let glassBase = BGRA(52, 51, 51, 255)
        let t1 = 0.25, bias1 = -24.0
        let isoBuf = try makeBuffer(320, 200) { _, _ in glassBase }
        let vis1 = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(strongBG.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias1 + t1 * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias1 + t1 * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias1 + t1 * Double(b.z)).rounded()))),
                255
            )
        }
        let isolated = CapturedFrame(windowID: 21, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let cached = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: vis1, background: strongBG, windowFrame: frame))

        // Weak-variance background with identical opacity: keep the stronger cached LUT locked.
        let weakBG = BackdropSample(pixelBuffer: try makeBuffer(40, 26) { x, _ in
            let v = UInt8(70 + (x * 36) / 39)
            return BGRA(v, v, v, 255)
        }, bounds: frame)
        let visWeak = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(weakBG.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias1 + t1 * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias1 + t1 * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias1 + t1 * Double(b.z)).rounded()))),
                255
            )
        }
        let sameDrag = GlassFit.resolve(isolated: isolated, visible: visWeak, background: weakBG,
                                        windowFrame: frame, cached: cached)
        XCTAssertNotNil(sameDrag.fit)
        XCTAssertFalse(sameDrag.shouldCache)
        XCTAssertFalse(sameDrag.evictCache)

        // User changes opacity slider to much more transparent (t = 0.55): must recalibrate.
        let t2 = 0.55, bias2 = -40.0
        let visChanged = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(strongBG.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias2 + t2 * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias2 + t2 * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias2 + t2 * Double(b.z)).rounded()))),
                255
            )
        }
        let changed = GlassFit.resolve(isolated: isolated, visible: visChanged, background: strongBG,
                                       windowFrame: frame, cached: cached)
        let updated = try XCTUnwrap(changed.fit)
        XCTAssertTrue(changed.shouldCache)
        let key = ((Int(glassBase.z) >> 3) << 10) | ((Int(glassBase.y) >> 3) << 5) | (Int(glassBase.x) >> 3)
        let entry = try XCTUnwrap(updated.lookupEntry(forKey: key))
        XCTAssertEqual(entry.transmission, t2, accuracy: 0.05)

        // When visible is unavailable, reuse only if isolated still matches the cached material key.
        let noVisSame = GlassFit.resolve(isolated: isolated, visible: nil, background: strongBG,
                                         windowFrame: frame, cached: updated)
        XCTAssertNotNil(noVisSame.fit)
        XCTAssertFalse(noVisSame.evictCache)

        let whiteBuf = try makeBuffer(320, 200) { _, _ in BGRA(240, 240, 240, 255) }
        let whiteIsolated = CapturedFrame(windowID: 21, pixelBuffer: whiteBuf, pointSize: frame.size,
                                          windowRect: CGRect(origin: .zero, size: frame.size),
                                          shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let noVisChangedTheme = GlassFit.resolve(isolated: whiteIsolated, visible: nil, background: strongBG,
                                                 windowFrame: frame, cached: updated)
        XCTAssertNil(noVisChangedTheme.fit)
        XCTAssertTrue(noVisChangedTheme.evictCache)
    }

    func testLiveScrollingTextBetweenIsolatedAndVisibleDoesNotBreakOrEvictGlassFit() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let glassBase = BGRA(46, 46, 46, 255)
        let t = 0.10, bias = -19.5
        let isoBuf = try makeBuffer(320, 200) { _, _ in glassBase }
        // Simulate live Terminal output scrolling between isolated and visible:
        // ~12% of samples turned into bright white text glyphs in `visible`.
        let visScrolled = try makeBuffer(320, 200) { x, y in
            if (y % 16 == 4 || y % 16 == 5) && (x % 9 < 5) {
                return BGRA(250, 250, 250, 255)
            }
            let b = try! readPixel(bg.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias + t * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias + t * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias + t * Double(b.z)).rounded()))),
                255
            )
        }
        let isolated = CapturedFrame(windowID: 22, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visScrolled,
                                                  background: bg, windowFrame: frame))
        XCTAssertGreaterThan(fit.coverage, 0.5)

        // Even over a completely flat dark backdrop WITH simultaneous scrolling white text,
        // resolve() must validate and preserve the cached fit without evicting it.
        let flatDarkBG = BackdropSample(pixelBuffer: try makeBuffer(40, 26) { _, _ in BGRA(20, 20, 20, 255) },
                                        bounds: frame)
        let visFlatScrolled = try makeBuffer(320, 200) { x, y in
            if (y % 14 < 3) && (x % 10 < 5) { return BGRA(252, 252, 252, 255) }
            return BGRA(28, 28, 28, 255)
        }
        let resolved = GlassFit.resolve(isolated: isolated, visible: visFlatScrolled, background: flatDarkBG,
                                        windowFrame: frame, cached: fit)
        XCTAssertNotNil(resolved.fit)
        XCTAssertFalse(resolved.evictCache)
    }

    func testDarkLowContrastBackdropWithStrongErrorReductionStillCalibratesTerminal() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        // Dark editor backdrop (like dark Apple Notes: RGB ~12..75, stdB ~18) with
        // +/-2 quantization/blur jitter causing R² ~0.38 despite >85% MAE reduction.
        let bg = BackdropSample(pixelBuffer: try makeBuffer(40, 26) { x, y in
            let v = UInt8(12 + ((x + y) * 60) / 64)
            return BGRA(v, v, v, 255)
        }, bounds: frame)
        let glassBase = BGRA(46, 46, 46, 255)
        let t = 0.075, bias = -19.5
        let isoBuf = try makeBuffer(320, 200) { _, _ in glassBase }
        let visBuf = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(bg.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            // Smooth +/-1.5 tile-level blur mismatch ripple
            let jitter = Double(((x / 24 + y / 24) % 3) - 1) * 1.4
            let v = UInt8(min(255, max(0, (Double(glassBase.x) + bias + t * Double(b.x) + jitter).rounded())))
            return BGRA(v, v, v, 255)
        }
        let isolated = CapturedFrame(windowID: 23, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
        XCTAssertGreaterThan(fit.coverage, 0.5)
        let key = ((Int(glassBase.z) >> 3) << 10) | ((Int(glassBase.y) >> 3) << 5) | (Int(glassBase.x) >> 3)
        let entry = try XCTUnwrap(fit.lookupEntry(forKey: key))
        XCTAssertEqual(entry.transmission, t, accuracy: 0.03)
        XCTAssertEqual(entry.biasR, bias, accuracy: 1.5)
    }

    func testHalfFloatLookupPreservesSubLevelBiasPrecision() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        let bg = try variedBackground(40, 26, bounds: frame)
        let glassBase = BGRA(46, 46, 46, 255)
        // Even bias -20.0 previously suffered +/-1.0 rounding error in 8-bit LUT (only odd integers representable).
        let t = 0.08, bias = -20.0
        let isoBuf = try makeBuffer(320, 200) { _, _ in glassBase }
        let visBuf = try makeBuffer(320, 200) { x, y in
            let b = try! readPixel(bg.pixelBuffer, x: min(39, x * 40 / 320), y: min(25, y * 26 / 200))
            return BGRA(
                UInt8(min(255, max(0, (Double(glassBase.x) + bias + t * Double(b.x)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.y) + bias + t * Double(b.y)).rounded()))),
                UInt8(min(255, max(0, (Double(glassBase.z) + bias + t * Double(b.z)).rounded()))),
                255
            )
        }
        let isolated = CapturedFrame(windowID: 24, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(origin: .zero, size: frame.size),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)
        let fit = try XCTUnwrap(GlassFit.estimate(isolated: isolated, visible: visBuf, background: bg, windowFrame: frame))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(fit.lookup), kCVPixelFormatType_64RGBAHalf)
        let key = ((Int(glassBase.z) >> 3) << 10) | ((Int(glassBase.y) >> 3) << 5) | (Int(glassBase.x) >> 3)
        let entry = try XCTUnwrap(fit.lookupEntry(forKey: key))
        XCTAssertEqual(entry.biasR, bias, accuracy: 0.45)
        XCTAssertEqual(entry.biasG, bias, accuracy: 0.45)
        XCTAssertEqual(entry.biasB, bias, accuracy: 0.45)
    }

    func testResolveBestSelectsCalibratedBlurScalePerWindowAndSkipsOpaque() throws {
        let frame = CGRect(x: 100, y: 100, width: 320, height: 200)
        // High-contrast 2x Retina backdrop combining text-like horizontal lines
        // (16 px / 8 pt tall bright stripes every 40 px / 20 pt) with macro contrast.
        let plateBuf = try makeBuffer(640, 400) { x, y in
            let brightLine = (y % 40) < 12 && (x % 96) < 68
            if brightLine { return BGRA(235, 240, 248, 255) }
            let base: UInt8 = x < 320 ? 18 : 64
            return BGRA(base, base, base, 255)
        }
        let plate = BackdropSample(pixelBuffer: plateBuf, bounds: frame)
        let glassBase = BGRA(46, 46, 46, 255)
        let isoBuf = try makeBuffer(640, 400) { _, _ in glassBase }
        let isolated = CapturedFrame(windowID: 25, pixelBuffer: isoBuf, pointSize: frame.size,
                                     windowRect: CGRect(x: 0, y: 0, width: 640, height: 400),
                                     shadow: ShadowInsets(), capturedAt: 0, ownerPID: 10)

        func renderVisible(for blur: DiffuseBlur, t: Double, bias: Double) throws -> CVPixelBuffer {
            let bg = try XCTUnwrap(DiffuseFeed.fromPlates([plate], blur: blur))
            let bw = CVPixelBufferGetWidth(bg.pixelBuffer), bh = CVPixelBufferGetHeight(bg.pixelBuffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(bg.pixelBuffer, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(bg.pixelBuffer, .readOnly) }
            let bgBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(bg.pixelBuffer))
            let bgStride = CVPixelBufferGetBytesPerRow(bg.pixelBuffer)
            return try makeBuffer(640, 400) { x, y in
                let bx = min(bw - 1, x * bw / 640)
                let by = min(bh - 1, y * bh / 400)
                let b = bgBase.advanced(by: by * bgStride).assumingMemoryBound(to: BGRA.self)[bx]
                return BGRA(
                    UInt8(min(255, max(0, (Double(glassBase.x) + bias + t * Double(b.x)).rounded()))),
                    UInt8(min(255, max(0, (Double(glassBase.y) + bias + t * Double(b.y)).rounded()))),
                    UInt8(min(255, max(0, (Double(glassBase.z) + bias + t * Double(b.z)).rounded()))),
                    255
                )
            }
        }

        // Crisp low-blur translucent window
        let visCrisp = try renderVisible(for: .crisp, t: 0.22, bias: -22.0)
        let resCrisp = GlassFit.resolveBest(isolated: isolated, visible: visCrisp, plates: [plate],
                                            windowFrame: frame, cached: nil)
        XCTAssertEqual(resCrisp.resolution.fit?.blur, .crisp)
        XCTAssertNotNil(resCrisp.diffuse)

        // Medium-blur Terminal-style window preserving soft text bands
        let visFine = try renderVisible(for: .fine, t: 0.16, bias: -20.0)
        let resFine = GlassFit.resolveBest(isolated: isolated, visible: visFine, plates: [plate],
                                           windowFrame: frame, cached: nil)
        XCTAssertEqual(resFine.resolution.fit?.blur, .fine)
        XCTAssertNotNil(resFine.diffuse)

        // Wide frosted NSVisualEffectView window
        let visWide = try renderVisible(for: .wide, t: 0.28, bias: -24.0)
        let resWide = GlassFit.resolveBest(isolated: isolated, visible: visWide, plates: [plate],
                                           windowFrame: frame, cached: nil)
        XCTAssertEqual(resWide.resolution.fit?.blur, .wide)
        XCTAssertNotNil(resWide.diffuse)

        // Opaque window exits fast with nil fit and nil diffuse
        let resOpaque = GlassFit.resolveBest(isolated: isolated, visible: isoBuf, plates: [plate],
                                             windowFrame: frame, cached: nil)
        XCTAssertNil(resOpaque.resolution.fit)
        XCTAssertNil(resOpaque.diffuse)
    }
}
