// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreVideo
import XCTest
@testable import Wobbly

final class WindowCaptureTests: XCTestCase {
    private func surface(scale: Int, alpha: UInt8) throws -> CVPixelBuffer {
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
                base[y * stride + x * 4 + 3] = inside ? alpha : 80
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

    func testRejectsTranslucentAndMismatchedFrames() throws {
        let size = CGSize(width: 200, height: 100)
        XCTAssertNil(WindowCapture.locateWindow(in: try surface(scale: 1, alpha: 120), size: size, scale: 1))
        XCTAssertNil(WindowCapture.locateWindow(in: try surface(scale: 2, alpha: 255), size: size, scale: 1))
    }
}
