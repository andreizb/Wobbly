// SPDX-License-Identifier: GPL-3.0-or-later
import CoreVideo
import XCTest
@testable import Wobbly

final class PaddedShadowTests: XCTestCase {
    // The asymmetric placement models a native capture with spare padding
    // at right/bottom. The outline shares every BGRA byte with the body.
    private func surface(scale: Int, rim: Int, leftRim: Int? = nil,
                         flatRight: Bool = false, flatTop: Bool = false,
                         thinProfile: Bool = false, hollow: Bool = false) throws -> (CVPixelBuffer, CGRect) {
        let w = 364 * scale, h = 212 * scale
        let width = w + 200 * scale, height = h + 200 * scale
        let left = 52 * scale, top = 30 * scale
        let right = left + w, bottom = top + h
        let x0 = left - (leftRim ?? rim), x1 = right + rim
        let y0 = top - rim, y1 = bottom + rim
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(image)
        memset(base, 0, pitch * height)
        for y in (y0 - 20 * scale)..<(y1 + 60 * scale) {
            for x in (x0 - 40 * scale)..<(x1 + 40 * scale) {
                let value: Int
                if x < x0 {
                    value = 1 + (40 * scale - (x0 - x)) / scale
                } else if x >= x1 {
                    let flat = flatRight || (thinProfile && abs(y - (top + h / 2)) >= 3)
                    value = flat ? 40 : 40 - (x - x1) / scale
                } else if y < y0 {
                    value = flatTop ? 20 : 1 + (20 * scale - (y0 - y)) / scale
                } else if y >= y1 {
                    value = 60 - (y - y1) / scale
                } else {
                    value = hollow && x > left + 10 && x < right - 10 &&
                        y > top + 10 && y < bottom - 10 ? 0 : 255
                }
                base[y * pitch + x * 4 + 3] = UInt8(value)
            }
        }
        return (image, CGRect(x: left, y: top, width: w, height: h))
    }

    func testIndistinguishableOpaqueRimKeepsNativeSizeAndCompleteFalloff() throws {
        for scale in [1, 2] {
            for rim in [1, 2] {
                let (buffer, body) = try surface(scale: scale, rim: rim)
                let (detected, shadow, percent) = try XCTUnwrap(WindowCapture.inspectWindow(
                    in: buffer, size: body.size, scale: CGFloat(scale), measure: true))
                XCTAssertEqual(detected, body)
                let border = CGFloat(rim) / CGFloat(scale)
                XCTAssertEqual(shadow, ShadowInsets(left: 40 + border, top: 20 + border,
                                                    right: 40 + border, bottom: 60 + border))
                XCTAssertEqual(percent, 0)
                let live = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: body.size, scale: CGFloat(scale)))
                XCTAssertEqual(live.0, body)
                XCTAssertEqual(live.1, shadow)
            }
        }
    }

    func testOddRimOnRetinaUsesWholePointAlignment() throws {
        let (buffer, body) = try surface(scale: 2, rim: 1, leftRim: 2)
        let (detected, shadow) = try XCTUnwrap(WindowCapture.locateWindow(in: buffer, size: body.size, scale: 2))
        XCTAssertEqual(detected, body)
        XCTAssertEqual(shadow.left, 41)
        XCTAssertEqual(shadow.right, 40.5)
    }

    func testRejectsUnprovenPlateausAndFlatOrSparselySupportedShadows() throws {
        for (buffer, body) in try [
            surface(scale: 1, rim: 1, flatRight: true),
            surface(scale: 1, rim: 2, flatTop: true),
            surface(scale: 1, rim: 1, thinProfile: true),
            surface(scale: 1, rim: 2, hollow: true),
            surface(scale: 1, rim: 3)
        ] {
            XCTAssertNil(WindowCapture.locateWindow(in: buffer, size: body.size, scale: 1))
        }
    }
}
