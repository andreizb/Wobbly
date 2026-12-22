// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import XCTest
@testable import Wobbly

final class VisibleWindowTests: XCTestCase {
    let frame = CGRect(x: -1100, y: 120, width: 900, height: 610)
    var target: WindowInfo { WindowInfo(id: 8, pid: 72, frame: frame) }
    let left = VisibleWindow.Display(id: 1, frame: CGRect(x: -1440, y: -120, width: 1440, height: 960),
                                     usable: CGRect(x: -1440, y: -80, width: 1440, height: 860), scale: 2)
    let right = VisibleWindow.Display(id: 2, frame: CGRect(x: 0, y: 0, width: 1280, height: 980),
                                      usable: CGRect(x: 0, y: 36, width: 1280, height: 875), scale: 1)

    private func entry(id: UInt32 = 8, pid: Int32 = 72, layer: Int = 0, alpha: Double = 1,
                       share: Int = 1, visible: Bool = true, rect: CGRect? = nil) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: id), kCGWindowOwnerPID as String: NSNumber(value: pid),
         kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
         kCGWindowSharingState as String: share, kCGWindowIsOnscreen as String: visible,
         kCGWindowBounds as String: (rect ?? frame).dictionaryRepresentation]
    }

    func testVisibleFrontmostWindowAllowsLayersBehindIt() {
        let bar = entry(id: 90, layer: 25, rect: CGRect(x: -1440, y: -120, width: 1440, height: 40))
        let behind = entry(id: 9, pid: 73)
        XCTAssertTrue(VisibleWindow.unobstructed(target, entries: [bar, entry(), behind]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [behind, entry()]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: []))
    }

    func testOverlayAndChangedTargetBlockReference() {
        for layer in [0, 3, 20, 25, 1000] {
            let overlay = entry(id: 9, layer: layer, alpha: 0.01,
                                rect: CGRect(x: frame.maxX - 1, y: frame.midY, width: 50, height: 30))
            XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [overlay, entry()]))
        }
        let moved = entry(rect: frame.offsetBy(dx: 1, dy: 0))
        var unknown = entry()
        unknown.removeValue(forKey: kCGWindowSharingState as String)
        for invalid in [moved, entry(id: 9), entry(pid: 70), entry(layer: 1), entry(alpha: 0),
                        entry(share: 0), entry(visible: false), unknown] {
            XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [invalid]))
        }
    }

    func testExactlyOneUsableDisplayWithMatchingGeometry() {
        let screens = [right, left]
        XCTAssertEqual(VisibleWindow.singleDisplay(for: frame, displays: screens), left)
        XCTAssertNil(VisibleWindow.singleDisplay(for: frame, displays: [left, left]))
        for blocked in [CGRect.zero, frame.offsetBy(dx: 0.25, dy: 0), frame.offsetBy(dx: 300, dy: 0),
                        frame.offsetBy(dx: 0, dy: -220), frame.offsetBy(dx: 0, dy: 80),
                        frame.offsetBy(dx: 3000, dy: 0)] {
            XCTAssertNil(VisibleWindow.singleDisplay(for: blocked, displays: screens))
        }
    }
}

extension VisibleWindowTests {
    func testOnlyKnownClearOwnOverlayCanPass() {
        let own = ProcessInfo.processInfo.processIdentifier
        let idle = entry(id: 30, pid: own, layer: 3)
        let foreign = entry(id: 30, pid: 9876, layer: 3)
        let another = entry(id: 31, pid: own, layer: 3)
        XCTAssertTrue(VisibleWindow.unobstructed(target, entries: [idle, entry()], emptyOverlays: [30]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [idle, entry()]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [foreign, entry()], emptyOverlays: [30]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [another, entry()], emptyOverlays: [30]))
    }

    func testOnlyWindowServerCursorAtHotspotCanPass() {
        let cursor = CGPoint(x: -630, y: 145)
        let level = Int(CGWindowLevelForKey(.cursorWindow))
        let key = kCGWindowOwnerName as String
        var item = entry(id: 65, pid: 21, layer: level, rect: CGRect(origin: cursor, size: CGSize(width: 19, height: 24)))
        item[key] = "Window Server"
        XCTAssertTrue(VisibleWindow.unobstructed(target, entries: [item, entry()], cursor: cursor))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [item, entry()]))
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [item, entry()], cursor: .zero))
        item[key] = "Another application"
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [item, entry()], cursor: cursor))
        item[key] = "Window Server"
        item[kCGWindowLayer as String] = 25
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [item, entry()], cursor: cursor))
        item[kCGWindowLayer as String] = level
        item[kCGWindowBounds as String] = frame.dictionaryRepresentation
        XCTAssertFalse(VisibleWindow.unobstructed(target, entries: [item, entry()], cursor: cursor))
    }
}

extension VisibleWindowTests {
    func testFractionalPointsRequireExactBackingPixels() {
        let shifted = frame.offsetBy(dx: 0.5, dy: -0.5)
        XCTAssertEqual(VisibleWindow.singleDisplay(for: shifted, displays: [left]), left)
        let standard = VisibleWindow.Display(id: left.id, frame: left.frame, usable: left.usable, scale: 1)
        XCTAssertNil(VisibleWindow.singleDisplay(for: shifted, displays: [standard]))
        XCTAssertNil(VisibleWindow.singleDisplay(for: frame.offsetBy(dx: 0.2, dy: 0), displays: [left]))
    }

    func testOnlyVerifiedFullDisplayDockPlaceholderIsSkipped() {
        let level = Int(CGWindowLevelForKey(.dockWindow))
        let key = kCGWindowOwnerName as String
        var item = entry(id: 91, pid: 205, layer: level, rect: left.frame)
        item[key] = "Dock"
        func status(_ overlay: [String: Any], display: VisibleWindow.Display? = nil,
                    pid: pid_t? = 205) -> VisibleWindow.Status {
            VisibleWindow.stackStatus(target, entries: [overlay, entry()], display: display ?? left, systemDockPID: pid)
        }
        XCTAssertEqual(status(item), .success)
        XCTAssertEqual(status(item, pid: nil), .dock)
        XCTAssertEqual(status(item, pid: 206), .dock)
        XCTAssertEqual(status(item, display: right), .dock)
        let unsafe = VisibleWindow.Display(id: left.id, frame: left.frame, usable: frame.insetBy(dx: 0, dy: 1), scale: 2)
        XCTAssertEqual(status(item, display: unsafe), .dock)
        var icon = item
        icon[kCGWindowBounds as String] = CGRect(x: frame.midX, y: frame.maxY - 5, width: 90, height: 90).dictionaryRepresentation
        XCTAssertEqual(status(icon), .dock)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [item, icon, entry()], display: left, systemDockPID: 205), .dock)
        icon[kCGWindowBounds as String] = left.frame.insetBy(dx: 1, dy: 0).dictionaryRepresentation
        XCTAssertEqual(status(icon), .dock)
        item[key] = "Other"
        XCTAssertEqual(status(item), .dock)
        item[key] = "Dock"
        item[kCGWindowLayer as String] = 3
        XCTAssertEqual(status(item), .overlay)
    }

    func testStageReasonsSeparateLossOfTargetFromLossOfPermission() {
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: []), .missing)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [[:]]), .malformed)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [entry(share: 0)]), .unshareable)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [entry(pid: 515)]), .identity)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [entry(rect: frame.offsetBy(dx: 0.5, dy: 0))]), .moved)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [entry(id: 9), entry()]), .foreground)
    }

    func testDistantForegroundWindowDoesNotBlockWhileNearbyShadowMarginBlocks() {
        let distant = entry(id: 12, pid: 80, rect: CGRect(x: frame.maxX + 120, y: frame.minY, width: 300, height: 300))
        let nearby = entry(id: 13, pid: 80, rect: CGRect(x: frame.maxX + 40, y: frame.minY, width: 300, height: 300))
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [distant, entry()]), .success)
        XCTAssertEqual(VisibleWindow.stackStatus(target, entries: [nearby, entry()]), .foreground)
    }
}
