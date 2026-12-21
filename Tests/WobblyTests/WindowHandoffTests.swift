// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import XCTest
@testable import Wobbly

final class WindowHandoffTests: XCTestCase {
    func testRegrabRequiresTheOriginalValidatedPointAndRecentRelease() {
        let point = CGPoint(x: 200, y: 20)
        XCTAssertTrue(WindowHandoff.canRegrab(anchor: point, local: point, elapsed: 0.08))
        XCTAssertFalse(WindowHandoff.canRegrab(anchor: nil, local: point, elapsed: 0.08))
        XCTAssertFalse(WindowHandoff.canRegrab(anchor: point, local: CGPoint(x: 204, y: 20), elapsed: 0.08))
        XCTAssertFalse(WindowHandoff.canRegrab(anchor: point, local: point, elapsed: 0.3))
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

    func testBackgroundCoversPendingMoveAcrossDisplays() {
        let start = CGRect(x: -600, y: 80, width: 900, height: 600)
        let next = start.offsetBy(dx: 92, dy: -45)
        let area = WindowHandoff.cover(native: start, requested: next.origin)
        XCTAssertTrue(area.contains(start))
        XCTAssertTrue(area.contains(next))
        XCTAssertFalse(WindowHandoff.externalMove(from: start, to: next, covered: area, elapsed: 0.016))
        XCTAssertTrue(WindowHandoff.externalMove(from: start, to: next, covered: area, elapsed: 0.2))
        XCTAssertTrue(WindowHandoff.externalMove(from: start, to: next.offsetBy(dx: 900, dy: 0), covered: area, elapsed: 0.01))
        XCTAssertFalse(WindowHandoff.externalMove(from: start, to: nil, covered: area, elapsed: 1))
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
}
