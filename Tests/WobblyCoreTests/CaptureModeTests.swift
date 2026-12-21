// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import WobblyCore

final class CaptureModeTests: XCTestCase {
    func testAutomaticBudget() {
        let mode = CaptureMode.automatic
        XCTAssertEqual(mode.framesPerSecond(pixels: 4_000_000, lowPower: false, hot: false), 60)
        XCTAssertEqual(mode.framesPerSecond(pixels: 4_000_001, lowPower: false, hot: false), 30)
        XCTAssertEqual(mode.framesPerSecond(pixels: 12_000_000, lowPower: false, hot: false), 30)
        XCTAssertNil(mode.framesPerSecond(pixels: 12_000_001, lowPower: false, hot: false))
        XCTAssertNil(mode.framesPerSecond(pixels: 1, lowPower: true, hot: false))
        XCTAssertNil(mode.framesPerSecond(pixels: 1, lowPower: false, hot: true))
    }

    func testExplicitModes() {
        XCTAssertNil(CaptureMode.snapshot.framesPerSecond(pixels: 1, lowPower: false, hot: false))
        XCTAssertEqual(CaptureMode.live.framesPerSecond(pixels: 13_000_000, lowPower: true, hot: false), 60)
        XCTAssertNil(CaptureMode.live.framesPerSecond(pixels: 0, lowPower: false, hot: false))
    }

    func testOnlyNewestFrameSurvives() {
        let frames = LatestFrame<Int>()
        XCTAssertNil(frames.take())
        for index in 1...1000 { frames.publish(index) }
        XCTAssertEqual(frames.take(), 1000)
        XCTAssertNil(frames.take())
    }

    func testDropsSupersededSurfaceImmediately() {
        final class Surface: Sendable {}
        let frames = LatestFrame<Surface>()
        var first: Surface? = Surface()
        weak var held: Surface?
        held = first
        frames.publish(first!)
        first = nil
        XCTAssertNotNil(held)
        frames.publish(Surface())
        XCTAssertNil(held)
    }
}
