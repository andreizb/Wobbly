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
}
