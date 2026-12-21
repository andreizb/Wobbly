// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import CoreGraphics
import WobblyCore
@testable import Wobbly

final class DragStartupTests: XCTestCase {
    @MainActor private func drag() -> DragSession {
        let window = WindowInfo(id: 1, pid: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let drag = DragSession(window: window, cursor: CGPoint(x: 600, y: 20))
        let model = WobblyModel(size: SIMD2(1200, 800), origin: .zero)
        model.grab(at: SIMD2(600, 20))
        drag.pendingModel = model
        return drag
    }

    @MainActor func testGripFollowsFirstMotionBeforeTextureArrives() async throws {
        let drag = drag()
        drag.trackMotion(to: CGPoint(x: 700, y: 20), at: 1)
        let model = try XCTUnwrap(drag.takeModel(at: 1.024))
        let grip = model.point(u: 0.5, v: 20.0 / 800)
        let bottom = model.point(u: 0.5, v: 1)
        XCTAssertGreaterThan(grip.x, 697)
        XCTAssertEqual(bottom.x, 600, accuracy: 0.1)
        XCTAssertGreaterThan(grip.x - bottom.x, 95)
        XCTAssertNil(drag.takeModel(at: 1.025))
    }

    @MainActor func testFlickReleasedBeforeCaptureStillSettles() async throws {
        let drag = drag()
        drag.trackMotion(to: CGPoint(x: 700, y: 20), at: 1)
        drag.trackMotion(to: CGPoint(x: 755, y: 45), at: 1.008)
        drag.mouseDown = false
        drag.releasedAt = 1.009
        drag.pendingModel?.release(origin: SIMD2(155, 25))
        let model = try XCTUnwrap(drag.takeModel(at: 1.035))
        XCTAssertGreaterThan(model.maxDisplacement, 10)
        XCTAssertFalse(model.isGrabbed)
        for _ in 0..<480 { model.step(1.0 / 120) }
        XCTAssertTrue(model.isSettled)
        XCTAssertEqual(model.origin, SIMD2(155, 25))
    }

    @MainActor func testLateScreenshotCannotReviveAnOldDrop() async {
        let drag = drag()
        drag.mouseDown = false
        drag.releasedAt = 1
        XCTAssertNil(drag.takeModel(at: 2))
    }

    func testBottomRetainsOriginalSpringTravel() {
        let m = WobblyModel(size: SIMD2(1200, 800), origin: .zero)
        m.grab(at: SIMD2(600, 20))
        var peak: Float = 0
        for i in 1...120 {
            let origin = SIMD2<Float>(Float(i) * 7.5, 0)
            m.moveGrab(to: origin + SIMD2(600, 20), origin: origin)
            m.step(1 / 120)
            peak = max(peak, abs(m.displacement(u: 0.5, v: 1).x))
        }
        XCTAssertEqual(peak, 153.92, accuracy: 1)
    }

    func testGripAcrossWindowAndRefreshRates() {
        for rate in [60, 120, 144] {
            for x: Float in [80, 320, 600, 1100] {
                let model = WobblyModel(size: SIMD2(1200, 800), origin: .zero)
                model.grab(at: SIMD2(x, 20))
                for i in 1...rate {
                    let delta = SIMD2<Float>(Float(i) * 900 / Float(rate), 0)
                    model.moveGrab(to: SIMD2(x, 20) + delta, origin: delta)
                    model.step(1 / Float(rate))
                    XCTAssertLessThan(abs(model.displacement(u: x / 1200, v: 0.025).x), 5)
                }
                model.release(origin: SIMD2(900, 0))
                model.grab(at: SIMD2(1000, 18))
                model.release(origin: SIMD2(900, 0))
                for _ in 0..<480 { model.step(1.0 / 120) }
                XCTAssertTrue(model.isSettled)
            }
        }
    }
}
