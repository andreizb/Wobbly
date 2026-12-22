// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest
import WobblyCore
@testable import Wobbly

final class DragStartupTests: XCTestCase {
    let source = CGRect(x: -1000, y: 120, width: 900, height: 600)
    let grip = CGPoint(x: -550, y: 139)
    @MainActor private func gesture() -> DragSession {
        DragSession(window: WindowInfo(id: 1, pid: 1, frame: source), cursor: grip)
    }
    private func warp(_ model: WobblyModel) -> Float {
        var grid: [SIMD4<Float>] = []
        model.fillVertices(tilesX: 16, tilesY: 14, outset: (44,22,44,55), into: &grid)
        return MeshDistortion(vertices: grid, tilesX: 16, tilesY: 14, size: model.size).points
    }

    @MainActor func testEveryDragBendsBeforeTextureArrives() async throws {
        for preset: WobblySettings in [.subtle, .realistic, .exaggerated, .extreme] {
            let session = gesture()
            session.move(to: CGPoint(x: -470, y: 139), target: CGPoint(x: -920, y: 120), settings: preset, time: 1)
            let spring = try XCTUnwrap(session.pending)
            XCTAssertTrue(spring.isGrabbed)
            XCTAssertGreaterThan(warp(spring), 10)
            session.deformer = session.pending
            session.pending = nil
            let active = try XCTUnwrap(session.model)
            XCTAssertTrue(spring === active)
            XCTAssertGreaterThan(warp(active), 10)
        }
    }

    @MainActor func testFlickBeforeFirstDrawableStillBendsAndSettlesAtRelease() async throws {
        let session = gesture()
        session.move(to: CGPoint(x: -500, y: 139), target: CGPoint(x: -950, y: 120), settings: .realistic, time: 1)
        let drop = CGPoint(x: -820, y: 130)
        session.letGo(at: CGPoint(x: -370, y: 149), target: drop, settings: .realistic, time: 1.004)
        let body = try XCTUnwrap(session.pending)
        XCTAssertFalse(body.isGrabbed)
        XCTAssertGreaterThan(warp(body), 25)
        session.move(to: grip, target: source.origin, settings: .realistic, time: 1.008)
        XCTAssertEqual(session.origin, drop)
        for _ in 0..<480 { body.step(1/120) }
        XCTAssertTrue(body.isSettled)
        XCTAssertEqual(body.origin, SIMD2(-820, 130))
    }

    @MainActor func testNativeMenuClampDoesNotDisplacePinnedCornerOnRelease() async throws {
        let session = gesture()
        let target = CGPoint(x: -840, y: 38)
        session.move(to: CGPoint(x: -390, y: 0), target: target, settings: .realistic, time: 1)
        session.letGo(at: CGPoint(x: -390, y: 0), target: target, settings: .realistic, time: 1.01)
        let body = try XCTUnwrap(session.pending)
        for _ in 0..<360 { body.step(1/120) }
        XCTAssertTrue(body.isSettled)
        XCTAssertEqual(body.origin, SIMD2(-840, 38))
    }

    @MainActor func testPressWithoutDragNeverCreatesMesh() async {
        let session = gesture()
        session.letGo(at: grip, target: source.origin, settings: .realistic, time: 1)
        XCTAssertNil(session.pending)
        XCTAssertNil(session.measured.start)
    }

    func testMovingAnUndeformedWindowCannotPass() {
        var m = WobbleMeasurement()
        m.start = 7
        m.record(7.010, warp: 0)
        m.record(7.020, warp: 0.1)
        m.record(0, warp: 100)
        m.record(6.999, warp: 80)
        XCTAssertEqual(m.report["deformed"],0)
        XCTAssertEqual(m.report["presented"],2)
        XCTAssertEqual(m.report["firstWarpMS"],-1)
        m.record(7.040, warp: 16)
        m.record(7.030, warp: 28)
        XCTAssertEqual(m.report["deformed"],2)
        XCTAssertEqual(m.report["peakWarp"],28)
        XCTAssertEqual(m.milliseconds(m.firstWarp),30,accuracy:0.0001)
        XCTAssertEqual(m.milliseconds(m.first),10,accuracy:0.0001)
    }

    func testFnControlReleasedBeforeOrAfterFirstMotion() {
        for before in [true, false] {
            var sequence = MouseSequence()
            sequence.begin(owned: true)
            if before { XCTAssertFalse(sequence.consume(.flagsChanged)) }
            XCTAssertTrue(sequence.consume(.leftMouseDragged))
            if !before { XCTAssertFalse(sequence.consume(.flagsChanged)) }
            XCTAssertTrue(sequence.consume(.leftMouseDragged))
            XCTAssertTrue(sequence.consume(.leftMouseUp))
            XCTAssertFalse(sequence.consume(.leftMouseUp))
            XCTAssertFalse(sequence.consume(.leftMouseDragged))
        }
    }
}
