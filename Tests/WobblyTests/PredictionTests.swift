// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import XCTest
@testable import Wobbly

final class PredictionTests: XCTestCase {
    func testPredictivePickupRequiresSameIdentityFrameAndFreshness() {
        let rect = CGRect(x: -1600, y: 120, width: 1200, height: 900)
        let a = WindowInfo(id: 5, pid: 28, frame: rect)
        XCTAssertTrue(WindowHandoff.matchesPrediction(a, a, age: 0.17))
        XCTAssertFalse(WindowHandoff.matchesPrediction(a, a, age: 0.67))
        for wrong in [WindowInfo(id: 5,pid: 44,frame: rect),WindowInfo(id: 4,pid: 28,frame: rect),
                      WindowInfo(id: 5,pid: 28,frame: rect.offsetBy(dx: 1, dy: 0))] {
            XCTAssertFalse(WindowHandoff.matchesPrediction(a, wrong, age: 0.01))
        }
        XCTAssertFalse(WindowHandoff.inPickupStrip(CGPoint(x: -1542,y: 135),frame: rect))
        XCTAssertTrue(WindowHandoff.inPickupStrip(CGPoint(x: -1250,y: 135),frame: rect))
        XCTAssertFalse(WindowHandoff.inPickupStrip(CGPoint(x: -1250,y: 160),frame: rect))
    }
}
