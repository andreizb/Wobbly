// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest
import WobblyCore
@testable import Wobbly

final class PickupTests: XCTestCase {
    func testMenuPassageIsFreeWhileHeldAndSafeOnRelease() {
        let safe = CGRect(x: -1728, y: 38, width: 1728, height: 1000)
        let grip = CGPoint(x: 410, y: 19)
        let point = CGPoint(x: -840, y: 0)
        let position = WindowHandoff.dragOrigin(cursor: point, grip: grip)
        XCTAssertEqual(position, CGPoint(x: -1250, y: -19))
        let frame = CGRect(origin: position, size: CGSize(width: 950, height: 720))
        XCTAssertFalse(WindowHandoff.atParkingPosition(frame, on: [safe]))
        let dropped = WindowHandoff.safeOrigin(frame, cursor: point, screens: [safe])
        XCTAssertEqual(dropped, CGPoint(x: -1250, y: 38))
        XCTAssertTrue(WindowHandoff.atParkingPosition(frame.offsetBy(dx: 1249, dy: 1056), on: [safe]))
        XCTAssertFalse(WindowHandoff.atParkingPosition(frame.offsetBy(dx: 1240, dy: 900), on: [safe]))
    }

    @MainActor func testWarmupDoesNotPauseSpringOrRewindOnFirstAttachment() async throws {
        let rect = CGRect(x: 100, y: 100, width: 1200, height: 800)
        let s = DragSession(window: WindowInfo(id: 1, pid: 1, frame: rect), cursor: CGPoint(x: 500, y: 119))
        s.move(to: CGPoint(x: 630, y: 119), target: CGPoint(x: 230, y: 100), settings: .realistic, time: 12.0)
        let body = try XCTUnwrap(s.pending)
        let before = body.positions
        s.advance(to: 12.049)
        XCTAssertNotEqual(body.positions, before)
        XCTAssertGreaterThan(body.maxDisplacement, 4)
        let now = body.positions
        s.deformer = body
        s.pending = nil
        s.advance(to: 12.047)
        XCTAssertEqual(body.positions, now)
        s.advance(to: 12.057)
        XCTAssertNotEqual(body.positions, now)
    }

    func testPresentationGapsMeasureActualFrames() {
        var m = WobbleMeasurement()
        m.start = 10
        m.ready = 10.008
        m.plateMasked = true
        m.liveFrames = 14
        m.plateFrames = 3
        m.diffuseFrames = 2
        m.estimatedMaterial = 42.5
        for index in 1...21 { m.record(10 + Double(index) * 0.008, warp: 40) }
        m.record(10.215, warp: 36)
        XCTAssertEqual(m.report["build"], 45)
        XCTAssertEqual(m.report["plateMasked"], 1)
        XCTAssertEqual(m.report["failureStage"], 0)
        XCTAssertEqual(m.report["liveFrames"], 14)
        XCTAssertEqual(m.report["plateFrames"], 3)
        XCTAssertEqual(m.report["diffuseFrames"], 2)
        XCTAssertEqual(m.report["estimatedMaterial"] ?? -1, 42.5, accuracy: 0.001)
        XCTAssertEqual(m.report["captureReadyMS"] ?? -1, 8, accuracy: 0.001)
        XCTAssertEqual(m.report["p95FrameGapMS"] ?? -1, 8, accuracy: 0.001)
        XCTAssertEqual(m.report["maxFrameGapMS"] ?? -1, 47, accuracy: 0.001)
    }
}
