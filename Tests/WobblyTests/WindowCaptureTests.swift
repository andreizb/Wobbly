// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreVideo
import XCTest
@testable import Wobbly

final class WindowCaptureTests: XCTestCase {
    private func surface(scale: Int, alpha: UInt8, rim: UInt8? = nil, shadow: UInt8 = 80,
                         opaqueText: Bool = false, rightAlpha: UInt8? = nil) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let width = 400 * scale, height = 300 * scale
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                           nil, &result), kCVReturnSuccess)
        let buffer = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, stride * height)
        for y in 10 * scale ..< 150 * scale {
            for x in 20 * scale ..< 260 * scale {
                let inside = (40 * scale ..< 240 * scale).contains(x) && (20 * scale ..< 120 * scale).contains(y)
                let border = inside && (x == 40 * scale || x == 240 * scale - 1 ||
                                         y == 20 * scale || y == 120 * scale - 1)
                let text = opaqueText && inside && (x == 120 * scale || y == 70 * scale)
                let fill = x >= 140 * scale ? (rightAlpha ?? alpha) : alpha
                let body = border ? (rim ?? fill) : fill
                base[y * stride + x * 4 + 3] = text ? 255 : (inside ? body : shadow)
            }
        }
        return buffer
    }

    func testShadowStaysInPointsAcrossDisplayScales() throws {
        for scale in [1, 2] {
            let buffer = try surface(scale: scale, alpha: 255)
            let size = CGSize(width: 200 * scale, height: 100 * scale)
            let (rect, shadow) = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: size, scale: CGFloat(scale)))
            XCTAssertEqual(rect, CGRect(x: 40 * scale, y: 20 * scale, width: 200 * scale, height: 100 * scale))
            XCTAssertEqual(shadow, ShadowInsets(left: 20, top: 10, right: 20, bottom: 30))
        }
    }

    func testShadowOnTranslucentGlassAndOnePixelBorder() throws {
        let cases: [(UInt8, UInt8?)] = [(120, nil), (55, 196), (0, 251)]
        for scale in [1, 2] {
            for (alpha, rim) in cases {
                let buffer = try surface(scale: scale, alpha: alpha, rim: rim, opaqueText: true)
                let size = CGSize(width: 200 * scale, height: 100 * scale)
                let (rect, shadow) = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: size, scale: CGFloat(scale)))
                XCTAssertEqual(rect, CGRect(x: 40 * scale, y: 20 * scale, width: 200 * scale, height: 100 * scale))
                XCTAssertEqual(shadow, ShadowInsets(left: 20, top: 10, right: 20, bottom: 30))
                XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
                let row = CVPixelBufferGetBytesPerRow(buffer) * (65 * scale)
                XCTAssertEqual(base[row + (40 * scale) * 4 + 3], rim ?? alpha)
                XCTAssertEqual(base[row + (100 * scale) * 4 + 3], alpha)
            }
        }
    }

    func testRejectsAmbiguousAndMismatchedFrames() throws {
        let size = CGSize(width: 200, height: 100)
        let ambiguous = try surface(scale: 1, alpha: 80, opaqueText: true)
        XCTAssertNil(WindowCapture.locateWindow(in: ambiguous, size: size, scale: 1))
        let glass = try surface(scale: 1, alpha: 120)
        XCTAssertNil(WindowCapture.locateWindow(in: glass, size: CGSize(width: 199, height: 100), scale: 1))
        XCTAssertNil(WindowCapture.locateWindow(in: glass, size: CGSize(width: 200, height: 99), scale: 1))
        XCTAssertNil(WindowCapture.locateWindow(in: glass, size: .zero, scale: 1))
        XCTAssertNil(WindowCapture.locateWindow(in: glass, size: size, scale: 0))
        XCTAssertNil(WindowCapture.locateWindow(in: try surface(scale: 2, alpha: 255), size: size, scale: 1))
    }

    func testStillInteriorAlphaExcludesShadowAndRimAtBothScales() throws {
        let cases: [(UInt8, UInt8, Double)] = [(255, 255, 0), (1, 254, 100), (120, 255, 50), (0, 0, 0)]
        for scale in [1, 2] {
            for (left, right, expected) in cases {
                let buffer = try surface(scale: scale, alpha: left, rim: 180, shadow: 80, rightAlpha: right)
                let size = CGSize(width: 200 * scale, height: 100 * scale)
                let (_, _, percent) = try XCTUnwrap(WindowCapture.inspectWindow(in: buffer, size: size,
                                                                               scale: CGFloat(scale), measure: true))
                XCTAssertEqual(percent, expected)
                let (_, _, live) = try XCTUnwrap(WindowCapture.inspectWindow(in: buffer, size: size,
                                                                            scale: CGFloat(scale), measure: false))
                XCTAssertEqual(live, -1)
            }
        }
    }

    func testBareStillContentAndUnknownMeasurements() throws {
        let buffer = try surface(scale: 1, alpha: 120, shadow: 0)
        let percent = try XCTUnwrap(WindowCapture.inspectBare(buffer, scale: 1))
        XCTAssertGreaterThan(percent, 0)
        XCTAssertLessThan(percent, 100)
        XCTAssertEqual(WindowCapture.inspectBare(buffer, scale: nil), -1)
        XCTAssertEqual(WindowCapture.inspectBare(buffer, scale: 30), -1)
        let frame = CapturedFrame(windowID: 1, pixelBuffer: buffer, pointSize: .zero, windowRect: .zero,
                                  shadow: ShadowInsets(), capturedAt: 0)
        XCTAssertEqual(frame.translucentPercent, -1)
    }

    func testBareWindowMustContainSomeContent() throws {
        XCTAssertFalse(WindowCapture.containsContent(try surface(scale: 1, alpha: 0, shadow: 0)))
        XCTAssertTrue(WindowCapture.containsContent(try surface(scale: 1, alpha: 60, shadow: 0)))
    }
}

extension WindowCaptureTests {
    func testAlternateMustRecoverInteriorAlphaWithAlignedBounds() {
        let rect = CGRect(x: 120, y: 120, width: 1400, height: 900)
        func accept(_ before: Double, _ after: Double, _ changed: CGRect? = nil) -> Bool {
            WindowCapture.improvesAlpha(original: before, alternative: after,
                                        rect: changed ?? rect, expected: rect)
        }
        XCTAssertTrue(accept(0, 60))
        XCTAssertFalse(accept(0, 0))
        XCTAssertFalse(accept(0, 0.3))
        XCTAssertFalse(accept(50, 90))
        XCTAssertFalse(accept(-1, 21))
        XCTAssertFalse(accept(0, 42, rect.offsetBy(dx: 4, dy: 0)))
        XCTAssertFalse(accept(0, 42, rect.insetBy(dx: 1, dy: 1)))
    }
}

extension WindowCaptureTests {
    /// Expansion is measured in backing pixels, not points. The returned
    /// native rect must stay unchanged, even for an asymmetric outer stroke.
    private func outlined(scale: Int, body: UInt8, stroke: UInt8, blue: UInt8 = 0,
                          margins: (Int, Int, Int, Int), shadow: UInt8 = 80) throws -> CVPixelBuffer {
        let buffer = try surface(scale: scale, alpha: body, shadow: shadow)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let (l, t, r, b) = margins
        for y in (20 * scale - t)..<(120 * scale + b) {
            for x in (40 * scale - l)..<(240 * scale + r) {
                guard x < 40 * scale || x >= 240 * scale || y < 20 * scale || y >= 120 * scale else { continue }
                let index = y * stride + x * 4
                base[index] = blue
                base[index + 3] = stroke
            }
        }
        return buffer
    }

    func testExpandedFrameKeepsNativeSizeAndCompleteShadow() throws {
        for scale in [1, 2] {
            for margins in [(1, 1, 1, 1), (2, 0, 0, 1), (0, 1, 1, 0), (2, 2, 2, 2)] {
                let buffer = try outlined(scale: scale, body: 162, stroke: 246, margins: margins)
                let expected = CGRect(x: 40 * scale, y: 20 * scale, width: 200 * scale, height: 100 * scale)
                let (rect, shadow, percent) = try XCTUnwrap(WindowCapture.inspectWindow(
                    in: buffer, size: expected.size, scale: CGFloat(scale), measure: true))
                XCTAssertEqual(rect, expected)
                XCTAssertEqual(shadow, ShadowInsets(left: 20, top: 10, right: 20, bottom: 30))
                XCTAssertEqual(percent, 100)
            }
        }
    }

    func testAntialiasedAndSameAlphaColouredOuterRimIsKeptWithoutDropShadow() throws {
        let expected = CGRect(x: 80, y: 40, width: 400, height: 200)
        let samples: [(UInt8, UInt8)] = [(254, 0), (255, 190)]
        for (stroke, colour) in samples {
            let buffer = try outlined(scale: 2, body: 255, stroke: stroke, blue: colour,
                                      margins: (1, 2, 1, 1), shadow: 0)
            let (rect, shadow) = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: expected.size, scale: 2))
            XCTAssertEqual(rect, expected)
            XCTAssertEqual(shadow, ShadowInsets(left: 0.5, top: 1, right: 0.5, bottom: 0.5))
        }
    }

    func testSoftSplitTransitionKeepsTheInnerFrame() throws {
        let expected = CGRect(x: 40, y: 20, width: 200, height: 100)
        for margins in [(1, 1, 1, 1), (2, 1, 2, 2)] {
            let buffer = try outlined(scale: 1, body: 96, stroke: 88, margins: margins)
            let (rect, _) = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: expected.size, scale: 1))
            XCTAssertEqual(rect, expected)
        }
    }

    func testNoExtraMarginWithoutStrokeEvidence() throws {
        let size = CGSize(width: 200, height: 100)
        for margins in [(1, 0, 0, 0), (1, 1, 1, 1), (0, 0, 2, 1)] {
            let flat = try outlined(scale: 1, body: 255, stroke: 255, margins: margins)
            XCTAssertNil(WindowCapture.locateWindow(in: flat, size: size, scale: 1))
        }
        let wrongSize = try outlined(scale: 1, body: 135, stroke: 254, margins: (3, 0, 0, 0))
        XCTAssertNil(WindowCapture.locateWindow(in: wrongSize, size: size, scale: 1))
    }
}
