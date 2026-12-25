// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import XCTest
@testable import Wobbly

final class CaptureStartTests: XCTestCase {
    func testPointerHoverCannotStartWithoutPress() {
        var gate = WindowHandoff.DragStartGate()
        XCTAssertFalse(gate.moved(to: CGPoint(x: -1250, y: 135)))
        XCTAssertFalse(gate.moved(to: CGPoint(x: -1240, y: 135)))
    }

    func testPlainPressAndJitterDoNotStartDrag() {
        var gate = WindowHandoff.DragStartGate()
        gate.press(at: CGPoint(x: 480, y: 162))
        XCTAssertFalse(gate.moved(to: CGPoint(x: 480, y: 162)))
        XCTAssertFalse(gate.moved(to: CGPoint(x: 480.5, y: 162.5)))
        gate.release()
        XCTAssertFalse(gate.moved(to: CGPoint(x: 490, y: 162)))
    }

    func testFirstPointOfMotionStartsDragUntilRelease() {
        var gate = WindowHandoff.DragStartGate()
        gate.press(at: CGPoint(x: 480, y: 162))
        XCTAssertTrue(gate.moved(to: CGPoint(x: 481, y: 162)))
        XCTAssertTrue(gate.moved(to: CGPoint(x: 480, y: 162)))
        gate.release()
        gate.press(at: CGPoint(x: 480, y: 162))
        XCTAssertFalse(gate.moved(to: CGPoint(x: 480.5, y: 162)))
    }

    func testEventTapIgnoresPointerMovement() {
        XCTAssertFalse(EventTap.eventTypes.contains(.mouseMoved))
        for type: CGEventType in [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged, .keyDown] {
            XCTAssertTrue(EventTap.eventTypes.contains(type))
        }
    }
}
