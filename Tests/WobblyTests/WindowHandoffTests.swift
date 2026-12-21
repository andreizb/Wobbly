// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import XCTest
@testable import Wobbly

final class WindowHandoffTests: XCTestCase {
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
}
