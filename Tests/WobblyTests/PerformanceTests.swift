// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest
import WobblyCore
@testable import Wobbly

final class PerformanceTests: XCTestCase {
    func testBusyApplicationFallsBackWithoutWaitingForAXQueue() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let gate = DispatchSemaphore(value: 0)
        AXBridge.queue(for: pid).async { _ = gate.wait(timeout: .now() + 1) }
        defer { gate.signal() }
        let info = WindowInfo(id: 0, pid: pid, frame: .zero)
        let start = CACurrentMediaTime()
        XCTAssertNil(AXBridge.titleBarCandidate(info, at: .zero))
        let elapsed = CACurrentMediaTime() - start
        XCTAssertLessThan(elapsed, 0.020)
        if ProcessInfo.processInfo.environment["WOBBLY_BENCH"] == "1" { print("BENCH busy AX ms", elapsed * 1000) }
    }

    func testCenterCancelsQueuedMoveAndRapidDragOnlyAppliesLatest() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let stub = AXUIElementCreateApplication(pid)
        let queue = AXBridge.queue(for: pid)
        var writes: [CGPoint] = []
        let mover = CoalescingMover { _, point in writes.append(point) }
        // Simulate an app that has not serviced any AX moves yet.
        queue.sync {
            for x in 0..<1000 { mover.move(stub, to: CGPoint(x: x, y: 30)) }
            mover.cancelPending()
        }
        queue.sync { XCTAssertTrue(writes.isEmpty) }
        queue.sync {
            for x in 0..<1000 { mover.move(stub, to: CGPoint(x: x, y: 40)) }
        }
        queue.sync { XCTAssertEqual(writes, [CGPoint(x: 999, y: 40)]) }
    }

    func testLatency() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WOBBLY_BENCH"] == "1")
        let model = WobblyModel(size: SIMD2(1440,900), origin: .zero, settings: .realistic)
        model.grab(at: SIMD2(300,20))
        var vertices = [SIMD4<Float>]()
        var checksum: Float = 0
        var times = [Double]()
        for batch in 0..<101 {
            let start = CACurrentMediaTime()
            for step in 0..<100 {
                let x = Float((batch * 100 + step) % 400)
                model.moveGrab(to: SIMD2(300+x,20), origin: SIMD2(x,0))
                model.step(1/120)
                model.fillVertices(tilesX: 16, tilesY: 14, outset: (40,20,40,60), into: &vertices)
                _ = MeshGrip(tilesX: 16, tilesY: 14).pin(&vertices, origin: model.origin,
                            size: model.size, grip: CGPoint(x: 300, y: 20))
                checksum += vertices[step].x
            }
            times.append((CACurrentMediaTime()-start)*10000)
        }
        times.sort()
        print("BENCH mesh us/frame median", times[50], "p95",times[95], "checksum", checksum)
        XCTAssertTrue(checksum.isFinite)
    }
}
