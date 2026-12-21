// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import simd
@testable import WobblyCore

final class NativeMeshTests: XCTestCase {
    func testFastReversalsNeverInvertTriangles() {
        var minimum: Float = 1
        for size: SIMD2<Float> in [SIMD2(320,180), SIMD2(1440,900), SIMD2(600,1200)] {
            for preset: WobblySettings in [.subtle, .realistic, .exaggerated, .extreme] {
                let grip = SIMD2<Float>(size.x * 0.18, 24)
                let model = WobblyModel(size: size, origin: .zero, settings: preset)
                model.grab(at: grip)
                var mesh = [SIMD4<Float>]()
                for i in 0..<90 {
                    let t = Float(i) / 8
                    let pos = SIMD2<Float>(550 * sin(t), 250 * cos(t * 2))
                    model.moveGrab(to: pos + grip, origin: pos)
                    model.step(1 / 120)
                    model.fillVertices(tilesX: 16, tilesY: 14, outset: (40,40,40,40), into: &mesh)
                    NativeMesh.cover(&mesh, columns: 19, origin: pos, size: size)
                    for y in 1...14 {
                        for x in 1...16 {
                            let a = y * 19 + x
                            let b = a + 1, c = a + 19, d = c + 1
                            for (i,j,k) in [(a,b,c),(b,d,c)] {
                                let u = mesh[j] - mesh[i], v = mesh[k] - mesh[i]
                                minimum = min(minimum,(u.x*v.y - u.y*v.x) / (size.x*size.y/224))
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(minimum, 0)
    }

    // Interpolate the actual two triangles used by Metal, rather than evaluating
    // the analytic surface at the nominal anchor.
    func testRenderedGripAgainstNativePath() {
        var worst: Float = 0
        var releaseError: Float = 0
        var mesh: [SIMD4<Float>] = []
        let size = SIMD2<Float>(1200, 800)
        for hz in [60, 120, 144] {
            for grip: SIMD2<Float> in [SIMD2(93,20), SIMD2(600,24), SIMD2(1096,45)] {
                let start = SIMD2<Float>(-1500,45)
                let model = WobblyModel(size: size, origin: start)
                model.grab(at: start + grip)
                var origin = start
                for i in 1...(2 * hz) {
                    let t = Float(i) / Float(hz)
                    origin = start + SIMD2(t * 1000, 90 * sin(4*t))
                    model.moveGrab(to: origin + grip, origin: origin)
                    model.step(1 / Float(hz))
                    model.fillVertices(tilesX: 16, tilesY: 14, outset: (40,40,40,40), into: &mesh)
                    NativeMesh.cover(&mesh, columns: 19, origin: origin, size: size)
                    let uv = grip / size * SIMD2(16, 14)
                    let row = Int(uv.y), col = Int(uv.x)
                    let x = uv.x - Float(col), y = uv.y - Float(row)
                    let a = (row+1) * 19 + col + 1
                    func point(_ i: Int) -> SIMD2<Float> { SIMD2(mesh[i].x, mesh[i].y) }
                    let rendered: SIMD2<Float>
                    if x + y <= 1 {
                        rendered = point(a)*(1-x-y) + point(a+1)*x + point(a+19)*y
                    } else {
                        rendered = point(a+20)*(x+y-1) + point(a+1)*(1-y) + point(a+19)*(1-x)
                    }
                    worst = max(worst, simd_distance(rendered, origin + grip))
                }
                model.release(origin: origin)
                for _ in 0..<480 { model.step(1/120) }
                releaseError = max(releaseError, simd_distance(model.origin, origin), model.maxDisplacement)
            }
        }
        print("BENCH raster grip peak pt", worst, "settled peak pt", releaseError)
        XCTAssertLessThan(worst, 1)
        XCTAssertLessThan(releaseError, 0.1)
    }
}
