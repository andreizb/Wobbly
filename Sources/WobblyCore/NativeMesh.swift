// SPDX-License-Identifier: GPL-3.0-or-later
import simd

/// Keep the leading edge flush with the live window while the trailing edge
/// stretches past it. No desktop texture, window hiding or second stream.
public enum NativeMesh {
    public static func cover(_ vertices: inout [SIMD4<Float>], columns: Int, origin: SIMD2<Float>, size: SIMD2<Float>) {
        let limit = simd_min(size * 0.30, SIMD2<Float>(repeating: 240))
        for index in vertices.indices {
            let item = vertices[index]
            let uv = SIMD2(item.z, item.w)
            let base = origin + uv * size
            let lag = simd_clamp(SIMD2(item.x, item.y) - base, -limit, limit)
            let weight = simd_clamp(uv, .zero, SIMD2(repeating: 1))
            let p = base + simd_min(lag, .zero) * (1 - weight) + simd_max(lag, .zero) * weight
            vertices[index] = SIMD4(p.x, p.y, item.z, item.w)
        }

        // Bound compression in every direction. For each triangle the smallest
        // eigenvalue of the symmetric Jacobian is at least min(a,d)-|b+c|/2.
        // Mixing the warp with identity preserves the edge constraints and
        // keeps the triangles facing forward even on violent reversals.
        let rows = vertices.count / columns
        let inverseX = Float(columns - 3) / size.x
        let inverseY = Float(rows - 3) / size.y
        var lower: Float = 1
        for y in 1..<(rows - 2) {
            for x in 1..<(columns - 2) {
                let i = y * columns + x
                let a = vertices[i], b = vertices[i+1]
                let c = vertices[i+columns], d = vertices[i+columns+1]
                let dx = (b-a) * inverseX, dy = (c-a) * inverseY
                let ex = (d-c) * inverseX, ey = (d-b) * inverseY
                lower = min(lower, min(dx.x, dy.y) - abs(dx.y + dy.x) * 0.5,
                                    min(ex.x, ey.y) - abs(ex.y + ey.x) * 0.5)
            }
        }
        guard lower < 0.08 else { return }
        let gain = 0.92 / (1 - lower)
        for i in vertices.indices {
            let item = vertices[i]
            let base = origin + SIMD2(item.z, item.w) * size
            let p = base + (SIMD2(item.x, item.y) - base) * gain
            vertices[i] = SIMD4(p.x, p.y, item.z, item.w)
        }
    }
}
