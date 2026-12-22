// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import Wobbly

final class GlassMapTests: XCTestCase {
    private let box = CGRect(x: 4, y: 2, width: 7, height: 5)

    /// First bytes are the top left RGBA pixel. Construct directly from a
    /// provider so a mirrored source context cannot hide a flipped conversion.
    private func reference(width: Int = 7, height: Int = 5) throws -> CGImage {
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                pixels.append(contentsOf: [UInt8(10 + 20*x), UInt8(30 + x + y), UInt8(15 + 40*y), 255])
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: flags),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func makeFrame(rect: CGRect? = nil, points: CGSize? = nil, percent: Double = 25) throws -> CapturedFrame {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 10, kCVPixelFormatType_32BGRA, nil, &result), kCVReturnSuccess)
        let source = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(source, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(source, []) }
        let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(source)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(source)
        memset(data, 0, 10 * stride)
        for y in 0..<10 {
            for x in 0..<16 {
                let i = stride * y + x * 4
                data[i] = 15
                data[i+1] = 23
                data[i+2] = 37
                data[i+3] = box.contains(CGPoint(x: x, y: y)) ? (x == 5 ? 119 : 255) : 48
            }
        }
        return CapturedFrame(windowID: 8, pixelBuffer: source, pointSize: points ?? box.size, windowRect: rect ?? box,
                             shadow: ShadowInsets(left: 4, top: 2, right: 5, bottom: 3), capturedAt: 12,
                             translucentPercent: percent, displayBound: true, ownerPID: 24)
    }

    private func bytes(_ buffer: CVPixelBuffer) throws -> [UInt8] {
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        var pixels: [UInt8] = []
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            let start = base + row * CVPixelBufferGetBytesPerRow(buffer)
            pixels.append(contentsOf: UnsafeBufferPointer(start: start, count: CVPixelBufferGetWidth(buffer) * 4))
        }
        return pixels
    }

    func testTopBottomAndEveryBackingPixelMatchOneToOneInBGRA() async throws {
        let image = try reference()
        for points in [box.size, CGSize(width: 3.5, height: 2.5)] {
            let input = try makeFrame(points: points)
            let result = await GlassMap.calibrated(input, reference: image)
            let map = try XCTUnwrap(result.appearance)
            XCTAssertEqual(CVPixelBufferGetWidth(map), 7)
            XCTAssertEqual(CVPixelBufferGetHeight(map), 5)
            let pixels = try bytes(map)
            XCTAssertEqual(Array(pixels.prefix(4)), [15, 30, 10, 255])
            XCTAssertEqual(Array(pixels.suffix(4)), [175, 40, 130, 255])
            for y in 0..<5 {
                for x in 0..<7 {
                    let i = (y * 7 + x) * 4
                    let expected: [UInt8] = [UInt8(15 + 40*y), UInt8(30 + x + y), UInt8(10 + 20*x), 255]
                    XCTAssertEqual(Array(pixels[i..<(i+4)]), expected)
                }
            }
        }
    }

    func testNativeAlphaAndShadowBytesAreNeverModified() async throws {
        let image = try reference()
        for percent in [-1.0, 0, 25, 100] {
            let input = try makeFrame(percent: percent)
            let before = try bytes(input.pixelBuffer)
            let result = await GlassMap.calibrated(input, reference: image)
            XCTAssertTrue(result.pixelBuffer === input.pixelBuffer)
            XCTAssertFalse(try XCTUnwrap(result.appearance) === input.pixelBuffer)
            XCTAssertEqual(try bytes(result.pixelBuffer), before)
            XCTAssertEqual(result.recoveredPercent, 100)
            XCTAssertEqual(result.translucentPercent, percent)
            XCTAssertEqual(result.ownerPID, 24)
            XCTAssertEqual(result.windowID, input.windowID)
            XCTAssertEqual(result.capturedAt, input.capturedAt)
            XCTAssertEqual(result.shadow, input.shadow)
            XCTAssertEqual(result.windowRect, input.windowRect)
            XCTAssertEqual(result.pointSize, input.pointSize)
            XCTAssertEqual(result.displayBound, input.displayBound)
        }
    }

    func testRefusesMismatchedDimensionsFractionalOffsetsAndOutOfBoundsCrops() async throws {
        let image = try reference()
        let input = try makeFrame()
        for wrong in [try reference(width: 6), try reference(height: 6)] {
            let unchanged = await GlassMap.calibrated(input, reference: wrong)
            XCTAssertNil(unchanged.appearance)
            XCTAssertEqual(unchanged.recoveredPercent, 0)
        }
        for invalid in [try makeFrame(rect: box.offsetBy(dx: 0.5, dy: 0)),
                        try makeFrame(rect: box.offsetBy(dx: -5, dy: 0)),
                        try makeFrame(rect: box.offsetBy(dx: 0, dy: 4)),
                        try makeFrame(points: CGSize(width: 7, height: 4))] {
            let unchanged = await GlassMap.calibrated(invalid, reference: image)
            XCTAssertNil(unchanged.appearance)
            XCTAssertTrue(unchanged.pixelBuffer === invalid.pixelBuffer)
        }
    }
}
