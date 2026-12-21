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

    @MainActor func testNativeClicksAndToolbarEditsNeverStartCapture() async {
        let drag = drag()
        drag.motionUntil = 1.05
        XCTAssertEqual(drag.sample(drag.window.frame, at: 1), .wait)
        XCTAssertEqual(drag.sample(drag.window.frame, at: 1.08), .pause)
        drag.release(at: 1.1)
        XCTAssertEqual(drag.sample(drag.window.frame, at: 1.16), .end)
        XCTAssertFalse(drag.observedMotion)
    }

    @MainActor func testOnlyActualNativeMotionRequestsCaptureOnce() async {
        let drag = drag()
        let frame = drag.window.frame
        XCTAssertEqual(drag.sample(frame.offsetBy(dx: 4, dy: 1), at: 1), .capture)
        for i in 1...100 {
            XCTAssertEqual(drag.sample(frame.offsetBy(dx: CGFloat(i), dy: 40), at: 1 + Double(i) / 120), .draw)
        }
        let drop = frame.offsetBy(dx: 100, dy: 40)
        drag.release(at: 2)
        XCTAssertEqual(drag.sample(drop, at: 2.03), .draw)
        XCTAssertTrue(drag.releaseCommitted)
        XCTAssertEqual(drag.origin, drop.origin)
        XCTAssertEqual(drag.sample(frame, at: 2.04), .end)
        XCTAssertEqual(drag.origin, drop.origin)
    }

    @MainActor func testLateNativeMoveAfterMouseUpAndWindowLoss() async {
        let drag = drag()
        let frame = drag.window.frame
        drag.release(at: 1)
        XCTAssertEqual(drag.sample(frame, at: 1.008), .wait)
        XCTAssertEqual(drag.sample(frame.offsetBy(dx: 42, dy: 3), at: 1.016), .capture)
        XCTAssertEqual(drag.sample(frame.insetBy(dx: 4, dy: 0), at: 1.02), .end)
        XCTAssertEqual(drag.sample(nil, at: 1.03), .end)
    }

    @MainActor func testPauseThenResumeKeepsModelAndCapture() async throws {
        let drag = drag()
        let frame = drag.window.frame
        XCTAssertEqual(drag.sample(frame, at: 1), .pause)
        XCTAssertEqual(drag.sample(frame.offsetBy(dx: 30, dy: 0), at: 1.5), .capture)
        let model = try XCTUnwrap(drag.takeModel(at: 1.52))
        drag.deformer = model
        for _ in 0..<480 { model.step(1 / 120) }
        XCTAssertEqual(drag.sample(frame.offsetBy(dx: 130, dy: 0), at: 6), .draw)
        XCTAssertTrue(drag.model === model)
        XCTAssertGreaterThan(model.maxDisplacement, 80)
    }

    func testCompositeCoversEveryEdgeAndPreservesSwing() {
        for rate in [60, 120, 144] {
            let size = SIMD2<Float>(1200, 800)
            let spring = WobblyModel(size: size, origin: .zero)
            spring.grab(at: SIMD2(600, 20))
            var vertices = [SIMD4<Float>]()
            var peak: Float = 0
            for i in 1...rate {
                let origin = SIMD2<Float>(Float(i) * 900 / Float(rate), 0)
                spring.moveGrab(to: origin + SIMD2(600, 20), origin: origin)
                spring.step(1 / Float(rate))
                spring.fillVertices(tilesX: 16, tilesY: 14, outset: (40,40,40,40), into: &vertices)
                NativeMesh.cover(&vertices, columns: 19, origin: origin, size: size)
                for v in vertices {
                    if v.z == 0 { XCTAssertLessThanOrEqual(v.x, origin.x + 0.001) }
                    if v.z == 1 { XCTAssertGreaterThanOrEqual(v.x, origin.x + size.x - 0.001) }
                    if v.w == 0 { XCTAssertLessThanOrEqual(v.y, origin.y + 0.001) }
                    if v.w == 1 { XCTAssertGreaterThanOrEqual(v.y, origin.y + size.y - 0.001) }
                    if v.z == 0 && v.w == 1 { peak = max(peak, origin.x - v.x) }
                }
            }
            XCTAssertGreaterThan(peak, 120)
        }
    }

    @MainActor func testFnControlReleasedBeforeOrAfterFirstMotion() async throws {
        for firstDrag in [false, true] {
            for releaseFirst: CGEventFlags in [.maskControl, .maskSecondaryFn] {
                let chord: CGEventFlags = [.maskSecondaryFn, .maskControl]
                let session = drag()
                var input = MouseSequence()
                session.shortcut = WindowHandoff.isLayoutChord(chord) && WindowHandoff.permitsTitleDrag(chord)
                input.begin(owned: session.shortcut)
                XCTAssertTrue(input.owned)
                let initial = session.window.frame
                if firstDrag {
                    XCTAssertTrue(input.consume(.leftMouseDragged))
                    XCTAssertEqual(session.sample(initial.offsetBy(dx: 30, dy: 0), at: 1), .capture)
                }
                for flags in [chord.subtracting(releaseFirst), CGEventFlags()] {
                    XCTAssertFalse(input.consume(.flagsChanged))
                    XCTAssertFalse(WindowHandoff.isLayoutCommand(flags, keyCode: 63))
                    XCTAssertTrue(input.owned)
                }
                XCTAssertTrue(input.consume(.leftMouseDragged))
                let moved = initial.offsetBy(dx: 105, dy: 12)
                XCTAssertEqual(session.sample(moved, at: 1.008), firstDrag ? .draw : .capture)
                let model = try XCTUnwrap(session.takeModel(at: 1.012))
                session.deformer = model
                XCTAssertGreaterThan(model.maxDisplacement, 60)
                XCTAssertEqual(session.origin, moved.origin)
                XCTAssertTrue(input.consume(.leftMouseUp))
                session.release(at: 1.015)
                XCTAssertFalse(input.owned)
                XCTAssertEqual(session.sample(moved, at: 1.05), .draw)
                for _ in 0..<480 { model.step(1 / 120) }
                XCTAssertTrue(model.isSettled)
                XCTAssertEqual(model.origin, SIMD2(105,12))
            }
        }
    }

    @MainActor func testValidatedShortcutWithEarlyTextureWaitsForPosition() async throws {
        let session = drag()
        session.shortcut = true
        session.motionUntil = 1.08
        session.deformer = try XCTUnwrap(session.takeModel(at: 1))
        XCTAssertEqual(session.sample(session.window.frame, at: 1.003), .wait)
        let actual = session.window.frame.offsetBy(dx: 60, dy: 9)
        XCTAssertEqual(session.sample(actual, at: 1.006), .capture)
        XCTAssertEqual(session.origin, actual.origin)
        XCTAssertGreaterThan(try XCTUnwrap(session.model).maxDisplacement, 40)
        XCTAssertNil(session.takeModel(at: 1.007))
    }

    func testNativeSequenceCannotBeStolenByModifiers() {
        var input = MouseSequence()
        input.begin(owned: false)
        for type: CGEventType in [.leftMouseDragged, .flagsChanged, .keyDown, .leftMouseDragged, .leftMouseUp] {
            XCTAssertFalse(input.consume(type))
        }
    }
}
