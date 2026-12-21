// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import XCTest
@testable import Wobbly

final class WindowHandoffTests: XCTestCase {
    func testTitleCandidateIsInsideWindow() {
        let frame = CGRect(x: -200, y: 30, width: 900, height: 600)
        XCTAssertTrue(WindowHandoff.isCandidate(CGPoint(x: -120, y: 54), in: frame))
        XCTAssertFalse(WindowHandoff.isCandidate(CGPoint(x: -220, y: 54), in: frame))
        XCTAssertFalse(WindowHandoff.isCandidate(CGPoint(x: -120, y: 250), in: frame))
    }

    func testFnControlDoesNotStealATitleBarDrag() {
        XCTAssertTrue(WindowHandoff.permitsTitleDrag([]))
        XCTAssertTrue(WindowHandoff.permitsTitleDrag(.maskSecondaryFn))
        XCTAssertTrue(WindowHandoff.permitsTitleDrag([.maskSecondaryFn, .maskControl]))
        XCTAssertFalse(WindowHandoff.permitsTitleDrag(.maskControl))
        XCTAssertFalse(WindowHandoff.permitsTitleDrag(.maskCommand))
        XCTAssertFalse(WindowHandoff.permitsTitleDrag([.maskControl, .maskSecondaryFn, .maskCommand]))
    }

    func testOnlyLayoutCommandsInterruptDragging() {
        let chord: CGEventFlags = [.maskControl, .maskSecondaryFn]
        for key: Int64 in [3, 8, 15, 123, 124, 125, 126] {
            XCTAssertTrue(WindowHandoff.isLayoutCommand(chord, keyCode: key))
            XCTAssertFalse(WindowHandoff.isLayoutCommand(.maskControl, keyCode: key))
        }
        XCTAssertFalse(WindowHandoff.isLayoutCommand(chord, keyCode: 63)) // Fn
        XCTAssertFalse(WindowHandoff.isLayoutCommand(chord, keyCode: 59)) // Control
        XCTAssertFalse(WindowHandoff.isLayoutCommand(chord.union(.maskCommand), keyCode: 8))
        XCTAssertFalse(WindowHandoff.isLayoutCommand(chord, keyCode: 49))
    }

    func testCenterChordWinsEvenWithAnotherModifier() {
        XCTAssertTrue(WindowHandoff.isLayoutChord([.maskControl, .maskSecondaryFn]))
        XCTAssertTrue(WindowHandoff.isLayoutChord([.maskSecondaryFn, .maskControl, .maskShift]))
        XCTAssertFalse(WindowHandoff.isLayoutChord([.maskSecondaryFn]))
        XCTAssertFalse(WindowHandoff.isLayoutChord([.maskControl]))
        XCTAssertFalse(WindowHandoff.isLayoutChord([.maskCommand, .maskControl]))
        XCTAssertFalse(WindowHandoff.isLayoutChord([]))
    }

    func testExternalCenterAndTileMove() {
        let parked = CGRect(x: 1920, y: 1080, width: 800, height: 600)
        XCTAssertTrue(WindowHandoff.hasMoved(from: parked, to: CGRect(x: 560, y: 240, width: 800, height: 600)))
        XCTAssertTrue(WindowHandoff.hasMoved(from: parked, to: parked.offsetBy(dx: -1920, dy: 0)))
        XCTAssertTrue(WindowHandoff.hasMoved(from: parked, to: parked.offsetBy(dx: 0, dy: -100)))
    }

    func testIgnoreOwnParkingNotificationsAndRounding() {
        let parked = CGRect(x: 1919, y: 1079, width: 800, height: 600)
        XCTAssertFalse(WindowHandoff.hasMoved(from: parked, to: parked))
        XCTAssertFalse(WindowHandoff.hasMoved(from: parked, to: parked.offsetBy(dx: -2, dy: 1)))
        XCTAssertFalse(WindowHandoff.hasMoved(from: parked, to: nil))
    }

    private let screens = [CGRect(x: 0, y: 25, width: 1440, height: 875),
                           CGRect(x: -1920, y: -300, width: 1920, height: 1050)]

    func testResizeCannotMasqueradeAsDrag() {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        XCTAssertTrue(WindowHandoff.sameSize(frame, frame.offsetBy(dx: 100, dy: 80)))
        XCTAssertFalse(WindowHandoff.sameSize(frame, frame.insetBy(dx: 2, dy: 3)))
    }

    func testRecoverFromCornerGapAndDisconnectedDisplay() {
        for origin in [CGPoint(x: 1439, y: 899), CGPoint(x: -1000, y: 790), CGPoint(x: 4800, y: -1400)] {
            var frame = CGRect(origin: origin, size: CGSize(width: 920, height: 600))
            XCTAssertFalse(WindowHandoff.reachable(frame, on: screens))
            frame.origin = WindowHandoff.safeOrigin(frame, cursor: CGPoint(x: 600, y: 400), screens: screens)
            XCTAssertTrue(WindowHandoff.reachable(frame, on: screens))
        }
    }

    func testKeepReachableWindowOnNegativeCoordinateDisplay() {
        let frame = CGRect(x: -1230, y: -120, width: 940, height: 600)
        XCTAssertEqual(WindowHandoff.safeOrigin(frame, cursor: .zero, screens: screens), frame.origin)
    }

    func testGapKeepsWindowNearPointerRegardlessOfMonitorOrder() {
        let left = CGRect(x: -2400, y: -400, width: 1600, height: 900)
        let right = CGRect(x: 0, y: 30, width: 1440, height: 870)
        let cursor = CGPoint(x: -790, y: 620)
        let frame = CGRect(x: -795, y: 612, width: 640, height: 400)
        for order in [[left, right], [right, left]] {
            let origin = WindowHandoff.safeOrigin(frame, cursor: cursor, screens: order)
            let result = CGRect(origin: origin, size: frame.size)
            XCTAssertTrue(WindowHandoff.reachable(result, on: [left]))
            XCTAssertLessThan(hypot(origin.x - frame.minX, origin.y - frame.minY), 250)
        }
    }

    func testContinuousDragAcrossDisplaysHasNoCornerJump() {
        for x in stride(from: -1800, through: 1300, by: 2) {
            let point = CGPoint(x: x, y: 200)
            let frame = CGRect(x: x - 440, y: 180, width: 880, height: 520)
            XCTAssertEqual(WindowHandoff.safeOrigin(frame, cursor: point, screens: screens), frame.origin)
        }
    }
}
