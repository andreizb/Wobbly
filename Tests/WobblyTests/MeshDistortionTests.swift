// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import simd
import WobblyCore
@testable import Wobbly

final class MeshDistortionTests: XCTestCase {
    func testRigidTranslationAndShadowNeverReportWarp() {
        var grid: [SIMD4<Float>] = []
        for size in [SIMD2<Float>(1440, 900), SIMD2(633, 419), SIMD2(212, 134)] {
            for (x,y) in [(3,3), (16,14), (20,20)] {
                let model = WobblyModel(size: size, origin: SIMD2(-2230, -841))
                model.fillVertices(tilesX: x, tilesY: y, outset: (32, 0, 40, 82), into: &grid)
                for i in grid.indices {
                    grid[i].x += 981
                    grid[i].y -= 257
                }
                grid[0].x -= 300
                let measure = MeshDistortion(vertices: grid, tilesX: x, tilesY: y, size: size)
                XCTAssertEqual(measure.points, 0, accuracy: 0.002)
                XCTAssertEqual(measure.bodyBounds.minX, -1249, accuracy: 0.002)
                XCTAssertEqual(measure.bodyBounds.minY, -1098, accuracy: 0.002)
                XCTAssertEqual(measure.bodyBounds.width, CGFloat(size.x), accuracy: 0.002)
                XCTAssertEqual(measure.bodyBounds.height, CGFloat(size.y), accuracy: 0.002)
                XCTAssertLessThan(measure.sceneBounds.minX, measure.bodyBounds.minX - 300)
            }
        }
    }

    func testPerimeterAndInteriorCountEvenWhenShadowIsAbsent() {
        let model = WobblyModel(size: SIMD2(640, 480), origin: .zero)
        var grid: [SIMD4<Float>] = []
        model.fillVertices(tilesX: 4, tilesY: 4, outset: (0,0,0,0), into: &grid)
        for i in [3 * 7 + 3, 5 * 7 + 5, 1 * 7 + 5] {
            var changed = grid
            changed[i].x -= 12
            changed[i].y += 5
            changed[0].x += 900
            XCTAssertEqual(MeshDistortion(vertices: changed, tilesX: 4, tilesY: 4,
                                          size: model.size).points, 13, accuracy: 0.001)
        }
        let empty = MeshDistortion(vertices: [], tilesX: 4, tilesY: 4, size: model.size)
        XCTAssertTrue(empty.bodyBounds.isNull)
        XCTAssertEqual(empty.points, 0)
    }

    func testRealSpringBendsAndSettlesAtEveryRefreshRate() {
        for rate in [60, 120, 144, 240] {
            let model = WobblyModel(size: SIMD2(1000, 700), origin: SIMD2(-1230, 144))
            let start = model.origin
            let grip = start + SIMD2(465, 20)
            var grid: [SIMD4<Float>] = []
            func distortion() -> Float {
                model.fillVertices(tilesX: 16, tilesY: 14, outset: (40,20,40,65), into: &grid)
                return MeshDistortion(vertices: grid, tilesX: 16, tilesY: 14, size: model.size).points
            }
            XCTAssertEqual(distortion(), 0, accuracy: 0.002)
            model.grab(at: grip)
            var peak: Float = 0
            for i in 1...(rate / 2) {
                let delta = SIMD2<Float>(720, 180) * (Float(i) / Float(rate))
                model.moveGrab(to: grip + delta, origin: start + delta)
                model.step(1 / Float(rate))
                peak = max(peak, distortion())
            }
            XCTAssertGreaterThan(peak, 10)
            model.release(origin: model.origin)
            for _ in 0..<(rate * 4) { model.step(1 / Float(rate)) }
            XCTAssertTrue(model.isSettled)
            model.snapToRest()
            XCTAssertEqual(distortion(), 0, accuracy: 0.002)
        }
    }
}
