// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import QuartzCore
import WobblyCore
@testable import Wobbly

final class DragComparisonTests: XCTestCase {
    let a = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
    let b = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testRealPresentationTimesAreDistinctFromMotionAndSubmission() throws {
        var trace = DragTrace(mode: .animated, start: 5)
        trace.recordMotion(5.004, screen: a)
        for t in [0, 4.999, 5.030, 5.010, 5.020, 5.020, 5.050] {
            trace.recordPresented(t, screen: a)
        }
        trace.release(5.055, target: CGPoint(x: -500, y: 20), observed: CGPoint(x: -490, y: 20))
        trace.recordPresented(5.080, screen: a)
        let r = trace.report(final: CGPoint(x: -497, y: 24))
        XCTAssertEqual(try XCTUnwrap(r.motion.firstMS), 4, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.presentation.firstMS), 10, accuracy: 1e-6)
        XCTAssertEqual(r.presentation.count, 4)
        XCTAssertEqual(try XCTUnwrap(r.presentation.medianMS), 10, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.presentation.p95MS), 20, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.presentation.jitterMS), 4.714045, accuracy: 1e-5)
        XCTAssertEqual(r.dropError, 5)
        XCTAssertEqual(try XCTUnwrap(r.movedAfterRelease), sqrt(65), accuracy: 1e-6)
    }

    func testNoPresentationAndUnknownDropAreNeverZeroLatency() {
        var trace = DragTrace(mode: .chord, start: 1)
        trace.recordMotion(1.020, screen: a)
        trace.release(1.025, target: .zero, observed: nil)
        trace.recordPresented(1.05, screen: a)
        let r = trace.report(final: nil)
        XCTAssertNil(r.presentation.firstMS)
        XCTAssertNil(r.presentation.jitterMS)
        XCTAssertNil(r.dropError)
        XCTAssertFalse(r.releasedModifiers)
        XCTAssertTrue(r.lines.contains(where: { $0.contains("No overlay") }))
    }

    func testTransparentFramesDoNotProveWobbleAfterModifierRelease() throws {
        var trace = DragTrace(mode: .chord, start: 5)
        trace.recordPresented(5.010, screen: a, warp: 0.02)
        trace.releasedChordDuringDrag()
        // The previous drawable completed late, after the keys came up.
        trace.recordPresented(5.020, screen: a, warp: 40, afterModifiers: false)
        trace.recordPresented(5.035, screen: a, warp: 22, afterModifiers: true)
        trace.release(5.04, target: .zero, observed: .zero)
        trace.recordPresented(5.05, screen: a, warp: 90, afterModifiers: true)
        let report = trace.report(final: .zero)
        XCTAssertEqual(report.peakWarp, 40)
        XCTAssertEqual(report.peakAfterModifiers, 22)
        XCTAssertEqual(try XCTUnwrap(report.firstWarpMS), 20, accuracy: 1e-6)
    }

    func testDifferentRefreshRatesDoNotCreateFakeCadenceSamples() throws {
        var trace = DragTrace(mode: .chord, start: 2)
        for (t, screen) in [(2.010, a), (2.020, a), (2.070, b), (2.090, b)] {
            trace.recordMotion(t, screen: screen)
            trace.recordPresented(t, screen: screen)
        }
        trace.releasedChordDuringDrag()
        let r = trace.report(final: nil)
        XCTAssertEqual(r.displays, 2)
        XCTAssertTrue(r.releasedModifiers)
        XCTAssertEqual(try XCTUnwrap(r.presentation.medianMS), 15, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.presentation.worstMS), 20, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.presentation.crossingMS), 50, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(r.motion.crossingMS), 50, accuracy: 1e-6)
    }

    // Exercise the production state transitions and vertex path, with no
    // WindowServer dependency. Durations below are CPU costs only.
    @MainActor func testTimedDragReplay() async throws {
        var baseline = [Double](), animated = [Double](), first = [Double]()
        var maxError: CGFloat = 0
        var checksum: Float = 0
        for rate in [60, 120, 144] {
            for mode in DragTrace.Mode.allCases {
                for delay in [0, 1, 3, 5] {
                    let info = WindowInfo(id: 1, pid: 1, frame: CGRect(x: -1400, y: 100, width: 900, height: 600))
                    let drag = DragSession(window: info, cursor: CGPoint(x: -1000, y: 120))
                    drag.shortcut = mode == .chord
                    let size = SIMD2<Float>(900,600)
                    let spring = WobblyModel(size: size, origin: SIMD2(-1400,100))
                    spring.grab(at: SIMD2(-1000,120))
                    if mode != .native { drag.pendingModel = spring }
                    var trace = DragTrace(mode: mode, start: 1)
                    var vertices = [SIMD4<Float>]()
                    var end = info.frame
                    var input = MouseSequence()
                    input.begin(owned: drag.shortcut)
                    for i in 1...rate {
                        let time = 1 + Double(i) / Double(rate)
                        if i == rate / 3 && drag.shortcut {
                            XCTAssertFalse(input.consume(.flagsChanged))
                            trace.releasedChordDuringDrag()
                        }
                        XCTAssertEqual(input.consume(.leftMouseDragged), drag.shortcut)
                        let x = -1400 + (1800 * Double(i) / Double(rate)).rounded()
                        let cursor = CGPoint(x: x + 400, y: 120)
                        var frame = CGRect(x: x, y: 100, width: 900, height: 600)
                        if drag.shortcut {
                            frame.origin = WindowHandoff.safeOrigin(frame, cursor: cursor, screens: [a,b])
                        }
                        let start = CACurrentMediaTime()
                        let action = drag.sample(frame, at: time)
                        if mode != .native && i == delay + 1 {
                            drag.deformer = drag.takeModel(at: time)
                        }
                        if let model = drag.model {
                            model.step(1 / Float(rate))
                            model.fillVertices(tilesX: 16, tilesY: 14, outset: (40,40,40,40), into: &vertices)
                            NativeMesh.cover(&vertices, columns: 19, origin: model.origin, size: size)
                            checksum += vertices[1 + 19 * 15].x
                        }
                        let us = (CACurrentMediaTime() - start) * 1e6
                        if mode == .native { baseline.append(us) }
                        else if i == delay + 1 { first.append(us) }
                        else if i > delay + 1 { animated.append(us) }
                        XCTAssertEqual(action, i == 1 ? .capture : .draw)
                        trace.recordMotion(time, screen: cursor.x < 0 ? a : b)
                        XCTAssertEqual(drag.origin, frame.origin)
                        XCTAssertEqual(drag.cursor, cursor)
                        end = frame
                    }
                    drag.release(at: 2.001)
                    trace.release(2.001, target: CGPoint(x: 400, y: 100), observed: drag.origin)
                    XCTAssertEqual(drag.sample(end, at: 2.04), .draw)
                    let report = trace.report(final: drag.origin)
                    XCTAssertEqual(report.displays, 2)
                    XCTAssertEqual(report.motion.count, rate)
                    XCTAssertEqual(report.releasedModifiers, mode == .chord)
                    maxError = max(maxError, try XCTUnwrap(report.dropError))
                    XCTAssertEqual(try XCTUnwrap(report.movedAfterRelease), 0)
                    XCTAssertNil(report.presentation.firstMS)
                    if let model = drag.model {
                        for _ in 0..<480 { model.step(1 / 120) }
                        XCTAssertTrue(model.isSettled)
                        XCTAssertEqual(model.origin, SIMD2(400,100))
                    }
                }
            }
        }
        XCTAssertEqual(maxError, 0)
        XCTAssertTrue(checksum.isFinite)
        if ProcessInfo.processInfo.environment["WOBBLY_BENCH"] == "1" {
            for (name, samples) in [("observer", baseline), ("first mesh", first), ("animated", animated)] {
                let t = samples.sorted()
                print("BENCH CPU us", name, "n", t.count, "median", t[t.count / 2], "p95", t[t.count * 95 / 100], "max", t.last!)
            }
            print("BENCH replay max release error pt", maxError)
        }
    }
}
