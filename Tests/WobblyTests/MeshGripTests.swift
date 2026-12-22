// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import simd
import WobblyCore
@testable import Wobbly

final class MeshGripTests: XCTestCase {
    private let mesh = MeshGrip(tilesX: 16, tilesY: 14)
    private typealias V = SIMD2<Float>
    private typealias Vertex = SIMD4<Float>

    private func grid(_ model: WobblyModel) -> [Vertex] {
        var result: [Vertex] = []
        model.fillVertices(tilesX: mesh.tilesX, tilesY: mesh.tilesY, outset: (35, 28, 36, 74), into: &result)
        return result
    }

    /// Independent barycentric sum for the triangles abc and bdc.
    private func sampled(_ vertices: [Vertex], size: V, grip: V) -> V {
        let q = grip / size * V(Float(mesh.tilesX), Float(mesh.tilesY))
        let i = min(Int(q.x), mesh.tilesX - 1), j = min(Int(q.y), mesh.tilesY - 1)
        let x = q.x - Float(i), y = q.y - Float(j)
        let columns = mesh.tilesX + 3
        let a = (j + 1) * columns + i + 1
        let d = max(0, x+y-1)
        let weights = [max(0, 1-x-y), x-d, y-d, d]
        var result = V.zero
        for (index, weight) in zip([a, a+1, a+columns, a+columns+1], weights) {
            let v = vertices[index]
            result += V(v.x, v.y) * weight
        }
        return result
    }

    @discardableResult
    private func pin(_ vertices: inout [Vertex], _ model: WobblyModel, _ local: V) -> Float {
        let point = CGPoint(x: CGFloat(local.x), y: CGFloat(local.y))
        let strength = mesh.pin(&vertices, origin: model.origin, size: model.size, grip: point)
        let error = sampled(vertices, size: model.size, grip: local) - (model.origin + local)
        XCTAssertLessThan(simd_length(error), 0.003)
        return strength
    }

    func testCenterAndTitleBarFollowFirstEventWithoutReducingUpstreamDistortion() {
        let start = V(-1830, -417), size = V(1024, 670)
        for local in [V(512, 335), V(623.5, 23.75), V(687.5, 39.5)] {
            let model = WobblyModel(size: size, origin: start)
            model.grab(at: start + local)
            let goal = start + V(48, 16)
            model.moveGrab(to: goal + local, origin: goal)
            let original = grid(model)
            let oldGrip = sampled(original, size: size, grip: local)
            XCTAssertGreaterThan(simd_length(oldGrip - (goal + local)), 10)
            var adjusted = original
            let gain = pin(&adjusted, model, local)
            let shift = goal + local - oldGrip
            let peak = original.reduce(Float(0)) { peak, a in
                let rest = goal + V(a.z, a.w) * size
                return max(peak, simd_length(V(a.x,a.y) + shift - rest))
            }
            // The centre click moves the visible surface less than the
            // corners, so its first sample can be inside the easing band.
            let fraction = min(1, max(0, (peak - 1) / 8))
            XCTAssertEqual(gain, 1 + 0.25 * fraction * fraction * (3 - 2 * fraction), accuracy: 0.001)
            XCTAssertGreaterThan(gain, 1.20)
            var maxError: Float = 0
            for (a, b) in zip(original, adjusted) {
                let rest = goal + V(a.z, a.w) * size
                let expected = rest + (V(a.x, a.y) + shift - rest) * gain
                let error = V(b.x, b.y) - expected
                maxError = max(maxError, simd_length(error))
                XCTAssertEqual(a.z, b.z)
                XCTAssertEqual(a.w, b.w)
            }
            XCTAssertLessThan(maxError, 0.003)
            let measured = MeshDistortion(vertices: adjusted, tilesX: mesh.tilesX, tilesY: mesh.tilesY, size: size)
            let originalWarp = MeshDistortion(vertices: original, tilesX: mesh.tilesX, tilesY: mesh.tilesY, size: size)
            XCTAssertGreaterThan(measured.points, 5)
            XCTAssertEqual(measured.points, originalWarp.points * gain, accuracy: 0.003)
        }
    }

    func testEdgesAndCornersExcludeTheShadowRing() {
        let size = V(810, 543), start = V(-2480, 61)
        let locations = [V.zero, V(810, 0), V(0, 543), size, V(810, 188), V(417, 543), V(0, 205), V(327, 0)]
        for local in locations {
            let model = WobblyModel(size: size, origin: start)
            model.grab(at: start + local)
            model.moveGrab(to: start + local + V(31, -8), origin: start + V(31, -8))
            var vertices = grid(model)
            XCTAssertEqual(pin(&vertices, model, local), 1.25, accuracy: 0.001)
        }
    }

    func testReleaseKeepsProjectionAndSettlesAtRigidOriginOnNegativeDisplay() {
        let local = V(484, 19), goal = V(-853, -224)
        let model = WobblyModel(size: V(911, 618), origin: V(-998, -254))
        model.grab(at: model.origin + local)
        model.moveGrab(to: goal + local, origin: goal)
        model.step(1/120)
        var before = grid(model)
        pin(&before, model, local)
        model.release(origin: goal)
        var after = grid(model)
        pin(&after, model, local)
        XCTAssertEqual(before, after)
        for _ in 0..<480 {
            model.step(1/120)
            after = grid(model)
            pin(&after, model, local)
            if model.isSettled { break }
        }
        XCTAssertTrue(model.isSettled)
        model.snapToRest()
        var settled = grid(model)
        XCTAssertEqual(pin(&settled, model, local), 1)
        let final = MeshDistortion(vertices: settled, tilesX: mesh.tilesX, tilesY: mesh.tilesY, size: model.size)
        XCTAssertEqual(final.points, 0, accuracy: 0.003)
        XCTAssertEqual(final.bodyBounds.minX, CGFloat(goal.x), accuracy: 0.003)
        XCTAssertEqual(final.bodyBounds.minY, CGFloat(goal.y), accuracy: 0.003)
    }

    func testLargeJumpAndReversalRetainPositiveTriangleAreaInBodyAndShadow() {
        let local = V(144, 19), size = V(610, 415)
        let model = WobblyModel(size: size, origin: V(-1600, -350))
        model.grab(at: model.origin + local)
        for goal in [V(3720, 1860), V(-3416, -1937), V(2620, -1200)] {
            model.moveGrab(to: goal + local, origin: goal)
            var vertices = grid(model)
            let strength = pin(&vertices, model, local)
            XCTAssertGreaterThan(strength, 0)
            XCTAssertLessThan(strength, 1)
            let columns = mesh.tilesX + 3
            var peak: Float = 0
            func xy(_ index: Int) -> V { V(vertices[index].x, vertices[index].y) }
            func area(_ a: V, _ b: V) -> Float { a.x * b.y - a.y * b.x }
            for i in vertices.indices {
                let v = vertices[i]
                peak = max(peak, simd_length(xy(i) - (goal + V(v.z, v.w) * size)))
                guard i % columns < columns - 1, i + columns + 1 < vertices.count else { continue }
                let a = xy(i), b = xy(i+1), c = xy(i+columns), d = xy(i+columns+1)
                let w = (vertices[i + 1].z - v.z) * size.x
                let h = (vertices[i + columns].w - v.w) * size.y
                XCTAssertGreaterThanOrEqual(area(b-a, c-a) / (w*h), 0.0995)
                XCTAssertGreaterThanOrEqual(area(d-c, d-b) / (w*h), 0.0995)
            }
            XCTAssertGreaterThan(peak, 8)
            XCTAssertTrue(peak.isFinite)
            model.step(1/60)
        }
    }

    func testPureShearKeepsFullTopToBottomWobbleEvenBeyondOldSlopeAndLagLimits() {
        let size = V(1024, 420), local = V(380, 17)
        let model = WobblyModel(size: size, origin: V(-1300, 110))
        for shear: Float in [-640, 640] {
            var vertices = grid(model)
            for k in vertices.indices {
                let v = min(1, max(0, vertices[k].w))
                vertices[k].x += shear * v
            }
            let gain = pin(&vertices, model, local)
            XCTAssertEqual(gain, 1.25, accuracy: 0.001)
            let top = sampled(vertices, size: size, grip: V(local.x, 0))
            let bottom = sampled(vertices, size: size, grip: V(local.x, size.y))
            XCTAssertEqual(bottom.x - top.x, shear * 1.25, accuracy: 0.003)
        }
    }

    func testSimultaneousAxisReversalStopsAtFirstJacobianRoot() {
        let model = WobblyModel(size: V(800, 700), origin: .zero)
        var vertices: [Vertex] = []
        model.fillVertices(tilesX: mesh.tilesX, tilesY: mesh.tilesY, outset: (0, 0, 0, 0), into: &vertices)
        // Reversing both directions still produces a positive final area.
        // The determinant (1 - 3g)^2 crosses 0.10 before either axis flips.
        for k in vertices.indices {
            vertices[k].x *= -2
            vertices[k].y *= -2
        }
        let gain = pin(&vertices, model, V(400, 350))
        XCTAssertEqual(gain, (1 - Float(0.1).squareRoot()) / 3, accuracy: 0.0002)
        XCTAssertLessThan(vertices[mesh.tilesX + 4].x, vertices[mesh.tilesX + 5].x)
    }

    func testExtraGainEasesOutBeforeRest() {
        let model = WobblyModel(size: V(960, 600), origin: .zero)
        var gains = [Float]()
        for distance: Float in [0, 0.5, 1, 2, 5, 8, 9, 20] {
            var vertices = grid(model)
            for k in vertices.indices {
                let y = min(1, max(0, vertices[k].w))
                vertices[k].x += y * distance
            }
            gains.append(pin(&vertices, model, V(480, 0)))
        }
        XCTAssertEqual(gains, gains.sorted())
        XCTAssertEqual(gains[1], 1)
        XCTAssertEqual(gains[4], 1.125, accuracy: 0.0002)
        XCTAssertEqual(gains.last, 1.25)
    }

    func testMenuGuardClipsOnlyTheShadowUntilBodyCrossesOnThatDisplay() {
        let screen = CGRect(x: -1600, y: -220, width: 1600, height: 1000)
        let model = WobblyModel(size: V(1024, 671), origin: V(-1480, -183))
        var vertices = grid(model)
        func measure() -> MeshDistortion {
            MeshDistortion(vertices: vertices, tilesX: mesh.tilesX, tilesY: mesh.tilesY, size: model.size)
        }
        let below = measure()
        XCTAssertEqual(below.topClipRows(in: screen, guardHeight: 36, pixelHeight: 2000), 72)
        XCTAssertEqual(below.topClipRows(in: screen, guardHeight: 36, pixelHeight: 1250), 45)
        XCTAssertEqual(below.topClipRows(in: screen, guardHeight: 0, pixelHeight: 2000), 0)
        XCTAssertEqual(below.topClipRows(in: screen, guardHeight: 5, pixelHeight: 2000), 0)
        vertices[mesh.tilesX + 9].y = -185
        XCTAssertEqual(measure().topClipRows(in: screen, guardHeight: 36, pixelHeight: 2000), 0)
    }
}
