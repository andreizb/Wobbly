// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import Wobbly

final class OutlineTemplateTests: XCTestCase {
    private let info = WindowInfo(id: 921, pid: 137, frame: CGRect(x: -72, y: 170, width: 8, height: 6))
    private let shadow = ShadowInsets(left: 1, top: 1, right: 2, bottom: 1.5)

    private func surface(_ w: Int, _ h: Int, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, w, h, format, nil, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func corner(_ u: Int, _ v: Int) -> UInt8 {
        let d = min(u, 15-u) + min(v, 11-v)
        return d == 0 ? 0 : d == 1 ? 94 : 255
    }

    private func frame(padded: Bool = true, body: UInt8 = 56, ambiguous: Bool = false,
                       pid: pid_t? = 137, displayBound: Bool = false, asTemplate: Bool = false) throws -> CapturedFrame {
        let w = padded ? 26 : 16, h = padded ? 21 : 12, margin = padded ? 4 : 0
        let box = CGRect(x: margin, y: margin, width: 16, height: 12)
        let buffer = try surface(w, h)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, stride * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * stride + x * 4
                let u = x - margin, v = y - margin
                if (0..<16).contains(u), (0..<12).contains(v) {
                    let alpha: UInt8 = ambiguous ? 123 : (u == 6 && v == 5 ? body : corner(u, v))
                    base[i] = min(body, alpha)
                    base[i+1] = min(body/2, alpha)
                    base[i+2] = min(body/3, alpha)
                    base[i+3] = alpha
                } else {
                    base[i] = 12
                    base[i+1] = 34
                    base[i+2] = 56
                    base[i+3] = u == -1 ? 226 : 75
                }
            }
        }
        return CapturedFrame(windowID: info.id, pixelBuffer: buffer, pointSize: info.frame.size,
                             windowRect: box, shadow: padded ? shadow : ShadowInsets(), capturedAt: 0,
                             translucentPercent: 0, displayBound: displayBound, ownerPID: pid,
                             isTemplate: asTemplate)
    }

    private func bytes(_ buffer: CVPixelBuffer) throws -> [UInt8] {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(buffer)
        var pixels: [UInt8] = []
        for y in 0..<CVPixelBufferGetHeight(buffer) {
            let start = base + y * CVPixelBufferGetBytesPerRow(buffer)
            pixels.append(contentsOf: UnsafeBufferPointer(start: start, count: 4 * width))
        }
        return pixels
    }

    func testEveryOldBodyPixelIsDiscardedIncludingTranslucentContent() async throws {
        let input = try frame()
        let before = try bytes(input.pixelBuffer)
        let template = await OutlineTemplate.make(input)
        let fresh = try surface(16, 12)
        let composed = try XCTUnwrap(template?.compose(fresh, for: info, shadow: true))
        XCTAssertTrue(composed.isTemplate)
        XCTAssertTrue(try XCTUnwrap(composed.appearance) === fresh)
        XCTAssertFalse(composed.pixelBuffer === input.pixelBuffer)
        XCTAssertEqual(composed.recoveredPercent, 100)
        XCTAssertEqual(composed.shadow, shadow)
        XCTAssertEqual(composed.windowRect, input.windowRect)
        XCTAssertEqual(composed.ownerPID, info.pid)
        XCTAssertEqual(try bytes(input.pixelBuffer), before)
        let after = try bytes(composed.pixelBuffer)
        for y in 0..<21 {
            for x in 0..<26 {
                let i = (y * 26 + x) * 4
                let rgba = Array(after[i..<(i+4)])
                if (4..<20).contains(x), (4..<16).contains(y) {
                    XCTAssertEqual(rgba, [0, 0, 0, corner(x-4, y-4)])
                } else if (2..<24).contains(x), (2..<19).contains(y) {
                    XCTAssertEqual(rgba, Array(before[i..<(i+4)]))
                } else {
                    XCTAssertEqual(rgba, [0, 0, 0, 0])
                }
            }
        }
        // Different body colours and interior alpha must yield identical templates.
        let other = await OutlineTemplate.make(try frame(body: 195))
        let second = try XCTUnwrap(other?.compose(fresh, for: info, shadow: true))
        XCTAssertEqual(try bytes(second.pixelBuffer), after)
    }

    func testRejectsWrongIdentitySizePixelFormatAndShadowMode() async throws {
        let result = await OutlineTemplate.make(try frame())
        let template = try XCTUnwrap(result)
        let fresh = try surface(16, 12)
        for target in [WindowInfo(id: 921, pid: 138, frame: info.frame),
                       WindowInfo(id: 922, pid: 137, frame: info.frame),
                       WindowInfo(id: 921, pid: 137, frame: info.frame.insetBy(dx: 0.25, dy: 0))] {
            XCTAssertFalse(template.matches(target, shadow: true))
            XCTAssertNil(template.compose(fresh, for: target, shadow: true))
        }
        let moved = WindowInfo(id: 921, pid: 137, frame: info.frame.offsetBy(dx: 90, dy: 7))
        XCTAssertTrue(template.matches(moved, shadow: true))
        XCTAssertNotNil(template.compose(fresh, for: moved, shadow: true))
        XCTAssertNil(template.compose(fresh, for: info, shadow: false))
        for wrong in [try surface(8, 6), try surface(15, 12), try surface(16, 13),
                      try surface(16, 12, format: kCVPixelFormatType_32ARGB)] {
            XCTAssertNil(template.compose(wrong, for: info, shadow: true))
        }
        let bare = await OutlineTemplate.make(try frame(padded: false))
        XCTAssertNil(bare?.compose(fresh, for: info, shadow: true))
        XCTAssertNotNil(bare?.compose(fresh, for: info, shadow: false))
    }

    func testRefusesUnverifiedOrAmbiguousSilhouettes() async throws {
        for input in [try frame(ambiguous: true), try frame(pid: nil), try frame(pid: 0),
                      try frame(displayBound: true), try frame(asTemplate: true)] {
            let result = await OutlineTemplate.make(input)
            XCTAssertNil(result)
        }
    }
}
