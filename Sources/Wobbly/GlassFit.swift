// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Foundation

/// Calibrated translucent material transport shared by MeshRenderer, WindowPickup
/// and synthetic MeshCheck. Both buffers are immutable while a draw is in flight.
struct GlassFit: @unchecked Sendable {
    let lookup: CVPixelBuffer
    let coverage: Double
    let mask: CVPixelBuffer?
    /// Calibration strength (`stdB * r2`) used to retain the highest-confidence
    /// fit across successive drags rather than drifting on weaker backgrounds.
    let quality: Double
    /// Calibrated backdrop blur scale (crisp / fine / wide) that best matched
    /// this window's on-screen pixels against the desktop behind it.
    let blur: DiffuseBlur
    /// Mean absolute RGB prediction error (0..255) on verified glass pixels at `blur`.
    let fitMAE: Double

    init(lookup: CVPixelBuffer, coverage: Double, mask: CVPixelBuffer? = nil,
         quality: Double = 0, blur: DiffuseBlur = .wide, fitMAE: Double = 0) {
        self.lookup = lookup
        self.coverage = coverage
        self.mask = mask
        self.quality = quality
        self.blur = blur
        self.fitMAE = fitMAE
    }

    struct Evaluation: Equatable, Sendable {
        let samples: Int
        let maeOpaque: Double
        let maeGlass: Double
        let p85Glass: Double

        /// Current visible pixels positively confirm the cached glass model
        /// (even over a uniform background where a fresh OLS slope cannot be fit).
        var isConfirmed: Bool {
            samples >= 48 && maeGlass <= 10.0 && p85Glass <= 14.0 &&
            maeGlass < maeOpaque * 0.60 && maeOpaque - maeGlass >= 2.0
        }

        /// At a uniform background whose brightness equals the material's
        /// crossover point (`bias + t * B ≈ 0`), opaque and glass predict the
        /// exact same color; do not falsely evict a verified glass fit there.
        var isAmbiguousCrossover: Bool {
            samples >= 48 && maeOpaque <= 2.5 && maeGlass <= 2.5
        }

        /// Current visible pixels closely match the opaque isolated surface while
        /// disagreeing with glass — positive evidence the window became opaque.
        var isOpaqueContradiction: Bool {
            samples >= 48 && maeOpaque <= 3.5 && maeGlass > maeOpaque + 2.0
        }

        /// Current visible pixels disagree with the cached glass model.
        var isContradicted: Bool {
            samples >= 32 && (maeGlass > maeOpaque + 2.0 || maeGlass > 14.0)
        }
    }

    struct Resolution: @unchecked Sendable {
        let fit: GlassFit?
        let shouldCache: Bool
        let evictCache: Bool
    }

    private struct Sample {
        let tile: UInt16
        let key: UInt16
        let ir: UInt8, ig: UInt8, ib: UInt8
        let vr: UInt8, vg: UInt8, vb: UInt8
        let br: Float, bg: Float, bb: Float
    }

    private struct FitParams {
        let transmission: Double
        let biasR: Double
        let biasG: Double
        let biasB: Double
    }

    private struct ChannelStats {
        var n: Double = 0
        var sB: (Double, Double, Double) = (0, 0, 0)
        var sD: (Double, Double, Double) = (0, 0, 0)
        var sBB: (Double, Double, Double) = (0, 0, 0)
        var sDD: (Double, Double, Double) = (0, 0, 0)
        var sBD: (Double, Double, Double) = (0, 0, 0)

        mutating func add(_ s: Sample) {
            let br = Double(s.br), bg = Double(s.bg), bb = Double(s.bb)
            let dr = Double(Int(s.vr) - Int(s.ir))
            let dg = Double(Int(s.vg) - Int(s.ig))
            let db = Double(Int(s.vb) - Int(s.ib))
            n += 1
            sB = (sB.0 + br, sB.1 + bg, sB.2 + bb)
            sD = (sD.0 + dr, sD.1 + dg, sD.2 + db)
            sBB = (sBB.0 + br * br, sBB.1 + bg * bg, sBB.2 + bb * bb)
            sDD = (sDD.0 + dr * dr, sDD.1 + dg * dg, sDD.2 + db * db)
            sBD = (sBD.0 + br * dr, sBD.1 + bg * dg, sBD.2 + bb * db)
        }

        func solve() -> (params: FitParams, stdB: Double, r2: Double, channelSlopes: [(stdB: Double, slope: Double)])? {
            guard n >= 16 else { return nil }
            let varBr = max(0, sBB.0 - sB.0 * sB.0 / n)
            let varBg = max(0, sBB.1 - sB.1 * sB.1 / n)
            let varBb = max(0, sBB.2 - sB.2 * sB.2 / n)
            let varDr = max(0, sDD.0 - sD.0 * sD.0 / n)
            let varDg = max(0, sDD.1 - sD.1 * sD.1 / n)
            let varDb = max(0, sDD.2 - sD.2 * sD.2 / n)
            let covR = sBD.0 - sB.0 * sD.0 / n
            let covG = sBD.1 - sB.1 * sD.1 / n
            let covB = sBD.2 - sB.2 * sD.2 / n

            let totalVarB = varBr + varBg + varBb
            let totalVarD = varDr + varDg + varDb
            let totalCov = covR + covG + covB
            guard totalVarB > 1 else { return nil }

            let t = totalCov / totalVarB
            let biasR = (sD.0 - t * sB.0) / n
            let biasG = (sD.1 - t * sB.1) / n
            let biasB = (sD.2 - t * sB.2) / n
            let stdB = sqrt(totalVarB / (3.0 * n))
            let r2 = totalVarD > 1 ? (totalCov * totalCov) / (totalVarB * totalVarD) : 0
            let slopes: [(Double, Double)] = [
                (sqrt(varBr / n), varBr > 1 ? covR / varBr : 0),
                (sqrt(varBg / n), varBg > 1 ? covG / varBg : 0),
                (sqrt(varBb / n), varBb > 1 ? covB / varBb : 0),
            ]
            return (FitParams(transmission: t, biasR: biasR, biasG: biasG, biasB: biasB), stdB, r2, slopes)
        }
    }

    @inline(__always)
    private static func predictionError(_ s: Sample, _ fit: FitParams) -> (opaque: Double, glass: Double, sqGlass: Double) {
        let er0 = abs(Double(Int(s.vr) - Int(s.ir)))
        let eg0 = abs(Double(Int(s.vg) - Int(s.ig)))
        let eb0 = abs(Double(Int(s.vb) - Int(s.ib)))

        let pr = min(255.0, max(0.0, Double(s.ir) + fit.biasR + fit.transmission * Double(s.br)))
        let pg = min(255.0, max(0.0, Double(s.ig) + fit.biasG + fit.transmission * Double(s.bg)))
        let pb = min(255.0, max(0.0, Double(s.ib) + fit.biasB + fit.transmission * Double(s.bb)))
        let er1 = abs(Double(s.vr) - pr)
        let eg1 = abs(Double(s.vg) - pg)
        let eb1 = abs(Double(s.vb) - pb)
        return ((er0 + eg0 + eb0) / 3.0, (er1 + eg1 + eb1) / 3.0, (er1 * er1 + eg1 * eg1 + eb1 * eb1) / 3.0)
    }

    private static func makeBGRA(width: Int, height: Int) -> CVPixelBuffer? {
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        if CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                               options as CFDictionary, &result) == kCVReturnSuccess {
            return result
        }
        result = nil
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil,
                                  &result) == kCVReturnSuccess else { return nil }
        return result
    }

    private static func makeRGBAHalf(width: Int, height: Int) -> CVPixelBuffer? {
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        if CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_64RGBAHalf,
                               options as CFDictionary, &result) == kCVReturnSuccess {
            return result
        }
        result = nil
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_64RGBAHalf, nil,
                                  &result) == kCVReturnSuccess else { return nil }
        return result
    }

    /// Decode one LUT entry in normalized RGB255 bias + transmission units,
    /// supporting both 16-bit half-float RGBA (calibrated) and legacy BGRA8.
    @inline(__always)
    private static func readLookup(_ base: UnsafeRawPointer, stride: Int, isHalf: Bool,
                                   key: Int) -> (biasR: Double, biasG: Double, biasB: Double, transmission: Double) {
        let row = base.advanced(by: (key >> 8) * stride)
        let x = key & 255
        if isHalf {
            let p = row.assumingMemoryBound(to: Float16.self).advanced(by: x * 4)
            let t = Double(p[3])
            guard t > 0 else { return (0, 0, 0, 0) }
            let br = (Double(p[0]) * 2.0 - 1.0) * 255.0
            let bg = (Double(p[1]) * 2.0 - 1.0) * 255.0
            let bb = (Double(p[2]) * 2.0 - 1.0) * 255.0
            return (br, bg, bb, t)
        } else {
            let p = row.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
            let ta = p[3]
            guard ta > 0 else { return (0, 0, 0, 0) }
            let bb = (Double(p[0]) / 255.0 * 2.0 - 1.0) * 255.0
            let bg = (Double(p[1]) / 255.0 * 2.0 - 1.0) * 255.0
            let br = (Double(p[2]) / 255.0 * 2.0 - 1.0) * 255.0
            return (br, bg, bb, Double(ta) / 255.0)
        }
    }

    func lookupEntry(forKey key: Int) -> (biasR: Double, biasG: Double, biasB: Double, transmission: Double)? {
        guard (0..<32768).contains(key),
              CVPixelBufferGetWidth(lookup) == 256, CVPixelBufferGetHeight(lookup) == 128 else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(lookup)
        guard fmt == kCVPixelFormatType_64RGBAHalf || fmt == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(lookup, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(lookup, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(lookup) else { return nil }
        return Self.readLookup(base, stride: CVPixelBufferGetBytesPerRow(lookup),
                               isHalf: fmt == kCVPixelFormatType_64RGBAHalf, key: key)
    }

    /// Estimate translucent glass regions by correlating `(visible - isolated)`
    /// against the blurred desktop behind the stationary window. Returns nil
    /// unless spatial support, background variance, positive per-channel slope,
    /// R² and error reduction all pass. Opaque panels never receive transmission.
    static func estimate(isolated: CapturedFrame, visible: CVPixelBuffer,
                         background: BackdropSample, windowFrame: CGRect,
                         blur: DiffuseBlur = .wide) -> GlassFit? {
        guard !isolated.isTemplate else { return nil }
        let isoBuf = isolated.pixelBuffer
        let bgBuf = background.pixelBuffer
        let box = isolated.windowRect
        guard CVPixelBufferGetPixelFormatType(isoBuf) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(visible) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(bgBuf) == kCVPixelFormatType_32BGRA,
              let boxX = Int(exactly: box.origin.x), let boxY = Int(exactly: box.origin.y),
              let boxW = Int(exactly: box.size.width), let boxH = Int(exactly: box.size.height),
              boxX >= 0, boxY >= 0, boxW >= 16, boxH >= 16,
              boxX + boxW <= CVPixelBufferGetWidth(isoBuf),
              boxY + boxH <= CVPixelBufferGetHeight(isoBuf),
              CVPixelBufferGetWidth(visible) == boxW,
              CVPixelBufferGetHeight(visible) == boxH,
              windowFrame.width > 0, windowFrame.height > 0,
              windowFrame.width.isFinite, windowFrame.height.isFinite,
              isolated.pointSize == windowFrame.size,
              !background.bounds.isEmpty, !background.bounds.isInfinite,
              background.bounds.intersects(windowFrame) else { return nil }

        let bgW = CVPixelBufferGetWidth(bgBuf), bgH = CVPixelBufferGetHeight(bgBuf)
        guard bgW >= 2, bgH >= 2 else { return nil }

        let scale = CGFloat(boxW) / windowFrame.width
        guard scale.isFinite, scale > 0 else { return nil }
        let gridW = min(64, max(8, Int((windowFrame.width / 16.0).rounded())))
        let gridH = min(48, max(6, Int((windowFrame.height / 16.0).rounded())))
        let tileCount = gridW * gridH

        let step = min(6, max(2, Int((min(Double(boxW), Double(boxH)) / 220.0).rounded())))
        let margin = max(step, min(min(boxW, boxH) / 10, Int((4.0 * scale).rounded())))
        guard boxW - 2 * margin >= step * 4, boxH - 2 * margin >= step * 4 else { return nil }

        guard CVPixelBufferLockBaseAddress(isoBuf, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(isoBuf, .readOnly) }
        guard CVPixelBufferLockBaseAddress(visible, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(visible, .readOnly) }
        guard CVPixelBufferLockBaseAddress(bgBuf, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(bgBuf, .readOnly) }

        guard let isoBase = CVPixelBufferGetBaseAddress(isoBuf)?.assumingMemoryBound(to: UInt8.self),
              let visBase = CVPixelBufferGetBaseAddress(visible)?.assumingMemoryBound(to: UInt8.self),
              let bgBase = CVPixelBufferGetBaseAddress(bgBuf)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let isoStride = CVPixelBufferGetBytesPerRow(isoBuf)
        let visStride = CVPixelBufferGetBytesPerRow(visible)
        let bgStride = CVPixelBufferGetBytesPerRow(bgBuf)

        let bgMinX = Double(background.bounds.minX), bgMinY = Double(background.bounds.minY)
        let bgInvW = 1.0 / Double(background.bounds.width), bgInvH = 1.0 / Double(background.bounds.height)
        let winMinX = Double(windowFrame.minX), winMinY = Double(windowFrame.minY)
        let invScale = 1.0 / Double(scale)

        @inline(__always)
        func sampleBG(_ u: Double, _ v: Double) -> (Float, Float, Float) {
            let fx = min(Double(bgW - 1), max(0.0, u * Double(bgW) - 0.5))
            let fy = min(Double(bgH - 1), max(0.0, v * Double(bgH) - 0.5))
            let x0 = Int(fx), y0 = Int(fy)
            let x1 = min(bgW - 1, x0 + 1), y1 = min(bgH - 1, y0 + 1)
            let tx = fx - Double(x0), ty = fy - Double(y0)
            let w00 = (1.0 - tx) * (1.0 - ty)
            let w10 = tx * (1.0 - ty)
            let w01 = (1.0 - tx) * ty
            let w11 = tx * ty
            let r0 = bgBase + y0 * bgStride
            let r1 = bgBase + y1 * bgStride
            let i00 = x0 * 4, i10 = x1 * 4
            let b = w00 * Double(r0[i00]) + w10 * Double(r0[i10]) + w01 * Double(r1[i00]) + w11 * Double(r1[i10])
            let g = w00 * Double(r0[i00+1]) + w10 * Double(r0[i10+1]) + w01 * Double(r1[i00+1]) + w11 * Double(r1[i10+1])
            let r = w00 * Double(r0[i00+2]) + w10 * Double(r0[i10+2]) + w01 * Double(r1[i00+2]) + w11 * Double(r1[i10+2])
            return (Float(r), Float(g), Float(b))
        }

        var samples: [Sample] = []
        samples.reserveCapacity(((boxW - 2 * margin) / step) * ((boxH - 2 * margin) / step))
        var keyDiffCounts: [UInt16: Int] = [:]
        var totalInterior = 0

        var py = margin
        while py < boxH - margin {
            let isoRow = isoBase + (boxY + py) * isoStride
            let isoUp = isoBase + (boxY + py - step) * isoStride
            let isoDn = isoBase + (boxY + py + step) * isoStride
            let visRow = visBase + py * visStride
            let visUp = visBase + (py - step) * visStride
            let visDn = visBase + (py + step) * visStride
            let gy = winMinY + (Double(py) + 0.5) * invScale
            let bgV = (gy - bgMinY) * bgInvH
            if bgV >= 0.0 && bgV < 1.0 {
                let ty = min(gridH - 1, py * gridH / boxH)
                var px = margin
                while px < boxW - margin {
                    totalInterior += 1
                    let ix = (boxX + px) * 4
                    if isoRow[ix + 3] == 255 {
                        let ib = isoRow[ix], ig = isoRow[ix + 1], ir = isoRow[ix + 2]
                        let lx = (boxX + px - step) * 4
                        let rx = (boxX + px + step) * 4
                        // Local flatness in the isolated buffer filters out
                        // text, icons, edges, and steep gradients before fitting.
                        let flat =
                            isoRow[lx + 3] == 255 && isoRow[rx + 3] == 255 &&
                            isoUp[ix + 3] == 255 && isoDn[ix + 3] == 255 &&
                            abs(Int(isoRow[lx]) - Int(ib)) <= 2 && abs(Int(isoRow[lx + 1]) - Int(ig)) <= 2 && abs(Int(isoRow[lx + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoRow[rx]) - Int(ib)) <= 2 && abs(Int(isoRow[rx + 1]) - Int(ig)) <= 2 && abs(Int(isoRow[rx + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoUp[ix]) - Int(ib)) <= 2 && abs(Int(isoUp[ix + 1]) - Int(ig)) <= 2 && abs(Int(isoUp[ix + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoDn[ix]) - Int(ib)) <= 2 && abs(Int(isoDn[ix + 1]) - Int(ig)) <= 2 && abs(Int(isoDn[ix + 2]) - Int(ir)) <= 2
                        if flat {
                            let vx = px * 4
                            if visRow[vx + 3] == 255 {
                                let vb = visRow[vx], vg = visRow[vx + 1], vr = visRow[vx + 2]
                                let vlx = (px - step) * 4
                                let vrx = (px + step) * 4
                                // Real blurred vibrancy is locally smooth in `visible`.
                                // Reject sharp glyphs/cursors that scrolled in between captures.
                                let visSmooth =
                                    visRow[vlx + 3] == 255 && visRow[vrx + 3] == 255 &&
                                    visUp[vx + 3] == 255 && visDn[vx + 3] == 255 &&
                                    abs(Int(visRow[vlx]) - Int(vb)) <= 12 && abs(Int(visRow[vlx + 1]) - Int(vg)) <= 12 && abs(Int(visRow[vlx + 2]) - Int(vr)) <= 12 &&
                                    abs(Int(visRow[vrx]) - Int(vb)) <= 12 && abs(Int(visRow[vrx + 1]) - Int(vg)) <= 12 && abs(Int(visRow[vrx + 2]) - Int(vr)) <= 12 &&
                                    abs(Int(visUp[vx]) - Int(vb)) <= 12 && abs(Int(visUp[vx + 1]) - Int(vg)) <= 12 && abs(Int(visUp[vx + 2]) - Int(vr)) <= 12 &&
                                    abs(Int(visDn[vx]) - Int(vb)) <= 12 && abs(Int(visDn[vx + 1]) - Int(vg)) <= 12 && abs(Int(visDn[vx + 2]) - Int(vr)) <= 12
                                if visSmooth {
                                    let gx = winMinX + (Double(px) + 0.5) * invScale
                                    let bgU = (gx - bgMinX) * bgInvW
                                    if bgU >= 0.0 && bgU < 1.0 {
                                        let key = UInt16(((Int(ir) >> 3) << 10) | ((Int(ig) >> 3) << 5) | (Int(ib) >> 3))
                                        let tx = min(gridW - 1, px * gridW / boxW)
                                        let (br, bg, bb) = sampleBG(bgU, bgV)
                                        samples.append(Sample(tile: UInt16(ty * gridW + tx), key: key,
                                                              ir: ir, ig: ig, ib: ib,
                                                              vr: vr, vg: vg, vb: vb,
                                                              br: br, bg: bg, bb: bb))
                                        if max(abs(Int(vr) - Int(ir)), max(abs(Int(vg) - Int(ig)), abs(Int(vb) - Int(ib)))) >= 3 {
                                            keyDiffCounts[key, default: 0] += 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                    px += step
                }
            }
            py += step
        }

        guard totalInterior > 0 else { return nil }
        let candidates = keyDiffCounts
            .filter { $0.value >= 48 }
            .sorted { $0.value > $1.value }
            .prefix(24)
            .map(\.key)
        guard !candidates.isEmpty else { return nil }

        // Index samples by key for fast per-key tile regression.
        let candidateSet = Set(candidates)
        var byKey: [UInt16: [Sample]] = [:]
        var neighborSamples: [UInt16: [Sample]] = [:]
        for s in samples {
            if candidateSet.contains(s.key) {
                byKey[s.key, default: []].append(s)
            }
        }

        var acceptedParams: [UInt16: FitParams] = [:]
        var acceptedGlassTiles = [Bool](repeating: false, count: tileCount)
        var conflictingOpaqueTiles = [Bool](repeating: false, count: tileCount)
        var bestQuality = 0.0
        var totalFitErr = 0.0
        var totalFitSamples = 0.0

        for key in candidates {
            guard let list = byKey[key], list.count >= 48 else { continue }
            var tileAbsD = [Double](repeating: 0, count: tileCount)
            var tileN = [Int](repeating: 0, count: tileCount)
            for s in list {
                let ti = Int(s.tile)
                tileN[ti] += 1
                let d = (abs(Double(Int(s.vr) - Int(s.ir))) +
                         abs(Double(Int(s.vg) - Int(s.ig))) +
                         abs(Double(Int(s.vb) - Int(s.ib)))) / 3.0
                tileAbsD[ti] += d
            }

            // Pass A: try full-key OLS first (preserves crossover tiles where D passes
            // through zero, e.g. subtle dark vibrancy). If diluted by an opaque region
            // sharing the same RGB5 key, seed from active tiles + their neighbors.
            var allStats = ChannelStats()
            for s in list { allStats.add(s) }
            let seedFit: (params: FitParams, stdB: Double, r2: Double, channelSlopes: [(stdB: Double, slope: Double)])
            if let whole = allStats.solve(),
               whole.params.transmission >= 0.022, whole.params.transmission <= 0.95,
               whole.r2 >= 0.30 {
                seedFit = whole
            } else {
                var seedTile = [Bool](repeating: false, count: tileCount)
                for ti in 0..<tileCount where tileN[ti] > 0 && tileAbsD[ti] / Double(tileN[ti]) >= 2.2 {
                    seedTile[ti] = true
                }
                var expandedSeed = seedTile
                for ty in 0..<gridH {
                    for tx in 0..<gridW {
                        let ti = ty * gridW + tx
                        guard !seedTile[ti], tileN[ti] > 0 else { continue }
                        if (tx > 0 && seedTile[ti - 1]) || (tx + 1 < gridW && seedTile[ti + 1]) ||
                           (ty > 0 && seedTile[ti - gridW]) || (ty + 1 < gridH && seedTile[ti + gridW]) {
                            expandedSeed[ti] = true
                        }
                    }
                }
                var initialStats = ChannelStats()
                for s in list where expandedSeed[Int(s.tile)] {
                    initialStats.add(s)
                }
                guard let seeded = initialStats.solve(),
                      seeded.params.transmission >= 0.022, seeded.params.transmission <= 0.95 else { continue }
                seedFit = seeded
            }

            // Pass B: classify every tile containing this key as glass vs opaque.
            var tileErrOpaque = [Double](repeating: 0, count: tileCount)
            var tileErrGlass = [Double](repeating: 0, count: tileCount)
            for s in list {
                let ti = Int(s.tile)
                let err = predictionError(s, seedFit.params)
                tileErrOpaque[ti] += err.opaque
                tileErrGlass[ti] += err.glass
            }
            var strongGlass = [Bool](repeating: false, count: tileCount)
            var strongOpaque = [Bool](repeating: false, count: tileCount)
            for ti in 0..<tileCount where tileN[ti] > 0 {
                let eo = tileErrOpaque[ti] / Double(tileN[ti])
                let eg = tileErrGlass[ti] / Double(tileN[ti])
                if eg + 1.0 < eo && eg <= 15.0 {
                    strongGlass[ti] = true
                } else if eo + 1.0 < eg && eo <= 2.5 {
                    strongOpaque[ti] = true
                }
            }
            var glassTiles = strongGlass
            for ty in 0..<gridH {
                for tx in 0..<gridW {
                    let ti = ty * gridW + tx
                    guard !glassTiles[ti], !strongOpaque[ti], tileN[ti] > 0 else { continue }
                    let eo = tileErrOpaque[ti] / Double(tileN[ti])
                    let eg = tileErrGlass[ti] / Double(tileN[ti])
                    guard eg <= 4.0 && eo <= 4.0 else { continue }
                    var neighbors = 0
                    if tx > 0 && strongGlass[ti - 1] { neighbors += 1 }
                    if tx + 1 < gridW && strongGlass[ti + 1] { neighbors += 1 }
                    if ty > 0 && strongGlass[ti - gridW] { neighbors += 1 }
                    if ty + 1 < gridH && strongGlass[ti + gridW] { neighbors += 1 }
                    if neighbors >= 2 { glassTiles[ti] = true }
                }
            }

            // Pass C: refit strictly on glass-classified tiles and apply all acceptance gates.
            var finalStats = ChannelStats()
            var activeTileCount = 0
            var minTX = gridW, maxTX = -1, minTY = gridH, maxTY = -1
            for ty in 0..<gridH {
                for tx in 0..<gridW {
                    let ti = ty * gridW + tx
                    if glassTiles[ti] {
                        activeTileCount += 1
                        minTX = min(minTX, tx); maxTX = max(maxTX, tx)
                        minTY = min(minTY, ty); maxTY = max(maxTY, ty)
                    }
                }
            }
            guard activeTileCount >= 4, (maxTX - minTX >= 1 || maxTY - minTY >= 1) else { continue }
            for s in list where glassTiles[Int(s.tile)] {
                finalStats.add(s)
            }
            guard finalStats.n >= 48, let refit = finalStats.solve() else { continue }
            let params = refit.params
            let subtle = params.transmission < 0.05
            guard params.transmission >= 0.024, params.transmission <= 0.92,
                  refit.stdB >= 6.0 else { continue }

            // Channel consistency: every channel with substantial background variance
            // must exhibit a positive slope in physical bounds.
            let variedChannels = refit.channelSlopes.filter { $0.stdB >= 6.0 }
            guard !variedChannels.isEmpty else { continue }
            guard refit.channelSlopes.allSatisfy({ $0.stdB < 8.0 || ($0.slope >= 0.012 && $0.slope <= 1.05) }) else {
                continue
            }

            var sumOpaque = 0.0, sumGlass = 0.0, sumSqGlass = 0.0, verifiedN = 0.0
            for s in list where glassTiles[Int(s.tile)] {
                let err = predictionError(s, params)
                sumOpaque += err.opaque
                sumGlass += err.glass
                sumSqGlass += err.sqGlass
                verifiedN += 1
            }
            guard verifiedN >= 48 else { continue }
            let maeOpaque = sumOpaque / verifiedN
            let maeGlass = sumGlass / verifiedN
            let rmseGlass = sqrt(sumSqGlass / (3.0 * verifiedN))
            let maxGlassMAE = subtle ? 4.0 : 14.0
            let maxRatio = subtle ? 0.45 : 0.55
            let minGain = subtle ? 1.5 : 2.5
            // Over dark low-contrast backdrops (e.g. a dark editor behind a dark
            // translucent terminal), 8-bit quantization limits raw R² to ~0.35-0.45
            // even when error reduction is >80% and all RGB channels agree on slope.
            let strongMatch = !subtle && maeOpaque >= 8.0 && maeGlass <= 3.0 && maeGlass < maeOpaque * 0.30
            let minR2 = subtle ? 0.70 : (strongMatch ? 0.30 : 0.45)
            guard refit.r2 >= minR2,
                  maeGlass <= maxGlassMAE, rmseGlass <= 18.0,
                  maeGlass < maeOpaque * maxRatio, maeOpaque - maeGlass >= minGain else { continue }

            acceptedParams[key] = params
            bestQuality = max(bestQuality, refit.stdB * refit.r2)
            totalFitErr += sumGlass
            totalFitSamples += verifiedN
            for ti in 0..<tileCount {
                if glassTiles[ti] { acceptedGlassTiles[ti] = true }
                if strongOpaque[ti] { conflictingOpaqueTiles[ti] = true }
            }
        }

        guard !acceptedParams.isEmpty else { return nil }

        // Check immediate +/-1 5-bit RGB dither neighbors only inside verified glass tiles.
        let primaryKeys = Array(acceptedParams.keys)
        var ditherCandidates = Set<UInt16>()
        for key in primaryKeys {
            let r5 = Int((key >> 10) & 31), g5 = Int((key >> 5) & 31), b5 = Int(key & 31)
            for dr in -1...1 {
                for dg in -1...1 {
                    for db in -1...1 where dr != 0 || dg != 0 || db != 0 {
                        let nr = r5 + dr, ng = g5 + dg, nb = b5 + db
                        guard (0...31).contains(nr), (0...31).contains(ng), (0...31).contains(nb) else { continue }
                        let nk = UInt16((nr << 10) | (ng << 5) | nb)
                        if acceptedParams[nk] == nil { ditherCandidates.insert(nk) }
                    }
                }
            }
        }
        if !ditherCandidates.isEmpty {
            for s in samples where ditherCandidates.contains(s.key) && acceptedGlassTiles[Int(s.tile)] {
                neighborSamples[s.key, default: []].append(s)
            }
            for (nk, nlist) in neighborSamples where nlist.count >= 8 {
                let r5 = Int((nk >> 10) & 31), g5 = Int((nk >> 5) & 31), b5 = Int(nk & 31)
                var bestParent: FitParams?
                var bestGlass = Double.infinity
                for key in primaryKeys {
                    let pr = Int((key >> 10) & 31), pg = Int((key >> 5) & 31), pb = Int(key & 31)
                    guard abs(pr - r5) <= 1, abs(pg - g5) <= 1, abs(pb - b5) <= 1,
                          let parent = acceptedParams[key] else { continue }
                    var eo = 0.0, eg = 0.0
                    for s in nlist {
                        let err = predictionError(s, parent)
                        eo += err.opaque; eg += err.glass
                    }
                    eo /= Double(nlist.count); eg /= Double(nlist.count)
                    if eg <= 14.0 && eg < eo * 0.6 && eo - eg >= 2.5 && eg < bestGlass {
                        bestGlass = eg
                        bestParent = parent
                    }
                }
                if let bestParent { acceptedParams[nk] = bestParent }
            }
        }

        // Build spatial mask: verified glass tiles + safe interior hole fill +
        // 1-tile edge dilation only into tiles with no opaque conflict.
        var maskGrid = acceptedGlassTiles
        // Track tiles that have flat samples of any accepted key that look opaque.
        var tileLooksOpaque = conflictingOpaqueTiles
        var tileAccN = [Int](repeating: 0, count: tileCount)
        var tileAccOpaque = [Int](repeating: 0, count: tileCount)
        for s in samples {
            guard let params = acceptedParams[s.key] else { continue }
            let ti = Int(s.tile)
            tileAccN[ti] += 1
            let err = predictionError(s, params)
            if err.opaque <= 3.0 && err.glass > err.opaque + 2.0 {
                tileAccOpaque[ti] += 1
            }
        }
        for ti in 0..<tileCount where tileAccN[ti] >= 2 && tileAccOpaque[ti] * 2 >= tileAccN[ti] {
            tileLooksOpaque[ti] = true
            maskGrid[ti] = false
        }

        // Fill small text/icon holes surrounded on >= 3 sides by glass.
        var filled = maskGrid
        for ty in 0..<gridH {
            for tx in 0..<gridW {
                let ti = ty * gridW + tx
                guard !maskGrid[ti], !tileLooksOpaque[ti] else { continue }
                var n = 0
                if tx > 0 && maskGrid[ti - 1] { n += 1 }
                if tx + 1 < gridW && maskGrid[ti + 1] { n += 1 }
                if ty > 0 && maskGrid[ti - gridW] { n += 1 }
                if ty + 1 < gridH && maskGrid[ti + gridW] { n += 1 }
                if n >= 3 { filled[ti] = true }
            }
        }
        maskGrid = filled

        // Safe 1-tile dilation into non-conflicting border/text tiles so glass reaches corners cleanly.
        var dilated = maskGrid
        for ty in 0..<gridH {
            for tx in 0..<gridW {
                let ti = ty * gridW + tx
                guard !maskGrid[ti], !tileLooksOpaque[ti], tileAccN[ti] == 0 else { continue }
                let touches =
                    (tx > 0 && maskGrid[ti - 1]) ||
                    (tx + 1 < gridW && maskGrid[ti + 1]) ||
                    (ty > 0 && maskGrid[ti - gridW]) ||
                    (ty + 1 < gridH && maskGrid[ti + gridW])
                if touches { dilated[ti] = true }
            }
        }
        maskGrid = dilated

        var covered = 0
        for s in samples where acceptedParams[s.key] != nil && maskGrid[Int(s.tile)] {
            covered += 1
        }
        let coverage = Double(covered) / Double(totalInterior)
        guard coverage >= 0.01 else { return nil }

        // Allocate and populate 256x128 RGBA16F lookup texture so bias and
        // transmission keep sub-0.01 RGB precision without 8-bit 2-level stepping.
        guard let lookupBuffer = makeRGBAHalf(width: 256, height: 128),
              CVPixelBufferLockBaseAddress(lookupBuffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(lookupBuffer, []) }
        guard let lookupRaw = CVPixelBufferGetBaseAddress(lookupBuffer) else { return nil }
        let lookupStride = CVPixelBufferGetBytesPerRow(lookupBuffer)
        let halfNeutral = Float16(0.5)
        let halfZero = Float16(0.0)
        for y in 0..<128 {
            let row = lookupRaw.advanced(by: y * lookupStride).assumingMemoryBound(to: Float16.self)
            for x in 0..<256 {
                let i = x * 4
                row[i] = halfNeutral; row[i + 1] = halfNeutral; row[i + 2] = halfNeutral; row[i + 3] = halfZero
            }
        }
        func encodeBiasHalf(_ bias: Double) -> Float16 {
            Float16(min(1.0, max(0.0, ((bias / 255.0) + 1.0) * 0.5)))
        }
        for (key, params) in acceptedParams {
            let x = Int(key & 255), y = Int(key >> 8)
            let row = lookupRaw.advanced(by: y * lookupStride).assumingMemoryBound(to: Float16.self)
            let i = x * 4
            row[i] = encodeBiasHalf(params.biasR)
            row[i + 1] = encodeBiasHalf(params.biasG)
            row[i + 2] = encodeBiasHalf(params.biasB)
            row[i + 3] = Float16(min(1.0, max(1.0 / 255.0, params.transmission)))
        }

        // Allocate and populate gridW x gridH BGRA8 spatial mask texture.
        guard let maskBuffer = makeBGRA(width: gridW, height: gridH),
              CVPixelBufferLockBaseAddress(maskBuffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(maskBuffer, []) }
        guard let maskBase = CVPixelBufferGetBaseAddress(maskBuffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let maskStride = CVPixelBufferGetBytesPerRow(maskBuffer)
        for y in 0..<gridH {
            let row = maskBase + y * maskStride
            for x in 0..<gridW {
                let value: UInt8 = maskGrid[y * gridW + x] ? 255 : 0
                let i = x * 4
                row[i] = value; row[i + 1] = value; row[i + 2] = value; row[i + 3] = value
            }
        }
        let meanFitMAE = totalFitSamples > 0 ? totalFitErr / totalFitSamples : 0
        return GlassFit(lookup: lookupBuffer, coverage: coverage, mask: maskBuffer,
                        quality: bestQuality, blur: blur, fitMAE: meanFitMAE)
    }

    /// Evaluate how accurately this calibrated LUT + mask predicts `visible`
    /// from `(isolated, background)` using the exact shader formula.
    func evaluate(isolated: CapturedFrame, visible: CVPixelBuffer,
                  background: BackdropSample, windowFrame: CGRect) -> Evaluation? {
        guard !isolated.isTemplate else { return nil }
        let isoBuf = isolated.pixelBuffer
        let bgBuf = background.pixelBuffer
        let box = isolated.windowRect
        let lutFmt = CVPixelBufferGetPixelFormatType(lookup)
        let lutIsHalf = lutFmt == kCVPixelFormatType_64RGBAHalf
        guard CVPixelBufferGetPixelFormatType(isoBuf) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(visible) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(bgBuf) == kCVPixelFormatType_32BGRA,
              (lutIsHalf || lutFmt == kCVPixelFormatType_32BGRA),
              CVPixelBufferGetWidth(lookup) == 256, CVPixelBufferGetHeight(lookup) == 128,
              let boxX = Int(exactly: box.origin.x), let boxY = Int(exactly: box.origin.y),
              let boxW = Int(exactly: box.size.width), let boxH = Int(exactly: box.size.height),
              boxX >= 0, boxY >= 0, boxW >= 16, boxH >= 16,
              boxX + boxW <= CVPixelBufferGetWidth(isoBuf),
              boxY + boxH <= CVPixelBufferGetHeight(isoBuf),
              CVPixelBufferGetWidth(visible) == boxW,
              CVPixelBufferGetHeight(visible) == boxH,
              windowFrame.width > 0, windowFrame.height > 0,
              isolated.pointSize == windowFrame.size,
              !background.bounds.isEmpty, background.bounds.intersects(windowFrame) else { return nil }

        let bgW = CVPixelBufferGetWidth(bgBuf), bgH = CVPixelBufferGetHeight(bgBuf)
        guard bgW >= 2, bgH >= 2 else { return nil }
        let scale = CGFloat(boxW) / windowFrame.width
        guard scale.isFinite, scale > 0 else { return nil }
        let step = min(6, max(2, Int((min(Double(boxW), Double(boxH)) / 220.0).rounded())))
        let margin = max(step, min(min(boxW, boxH) / 10, Int((4.0 * scale).rounded())))
        guard boxW - 2 * margin >= step * 4, boxH - 2 * margin >= step * 4 else { return nil }

        guard CVPixelBufferLockBaseAddress(isoBuf, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(isoBuf, .readOnly) }
        guard CVPixelBufferLockBaseAddress(visible, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(visible, .readOnly) }
        guard CVPixelBufferLockBaseAddress(bgBuf, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(bgBuf, .readOnly) }
        guard CVPixelBufferLockBaseAddress(lookup, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(lookup, .readOnly) }
        var lockedMask = false
        if let mask {
            guard CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return nil }
            lockedMask = true
        }
        defer { if lockedMask, let mask { CVPixelBufferUnlockBaseAddress(mask, .readOnly) } }

        guard let isoBase = CVPixelBufferGetBaseAddress(isoBuf)?.assumingMemoryBound(to: UInt8.self),
              let visBase = CVPixelBufferGetBaseAddress(visible)?.assumingMemoryBound(to: UInt8.self),
              let bgBase = CVPixelBufferGetBaseAddress(bgBuf)?.assumingMemoryBound(to: UInt8.self),
              let lutRaw = CVPixelBufferGetBaseAddress(lookup) else { return nil }
        let maskBase = mask.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
        let maskW = mask.map { CVPixelBufferGetWidth($0) } ?? 0
        let maskH = mask.map { CVPixelBufferGetHeight($0) } ?? 0
        let maskStride = mask.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let isoStride = CVPixelBufferGetBytesPerRow(isoBuf)
        let visStride = CVPixelBufferGetBytesPerRow(visible)
        let bgStride = CVPixelBufferGetBytesPerRow(bgBuf)
        let lutStride = CVPixelBufferGetBytesPerRow(lookup)

        let bgMinX = Double(background.bounds.minX), bgMinY = Double(background.bounds.minY)
        let bgInvW = 1.0 / Double(background.bounds.width), bgInvH = 1.0 / Double(background.bounds.height)
        let winMinX = Double(windowFrame.minX), winMinY = Double(windowFrame.minY)
        let invScale = 1.0 / Double(scale)

        @inline(__always)
        func sampleBG(_ u: Double, _ v: Double) -> (Double, Double, Double) {
            let fx = min(Double(bgW - 1), max(0.0, u * Double(bgW) - 0.5))
            let fy = min(Double(bgH - 1), max(0.0, v * Double(bgH) - 0.5))
            let x0 = Int(fx), y0 = Int(fy)
            let x1 = min(bgW - 1, x0 + 1), y1 = min(bgH - 1, y0 + 1)
            let tx = fx - Double(x0), ty = fy - Double(y0)
            let w00 = (1.0 - tx) * (1.0 - ty)
            let w10 = tx * (1.0 - ty)
            let w01 = (1.0 - tx) * ty
            let w11 = tx * ty
            let r0 = bgBase + y0 * bgStride
            let r1 = bgBase + y1 * bgStride
            let i00 = x0 * 4, i10 = x1 * 4
            let b = w00 * Double(r0[i00]) + w10 * Double(r0[i10]) + w01 * Double(r1[i00]) + w11 * Double(r1[i10])
            let g = w00 * Double(r0[i00 + 1]) + w10 * Double(r0[i10 + 1]) + w01 * Double(r1[i00 + 1]) + w11 * Double(r1[i10 + 1])
            let r = w00 * Double(r0[i00 + 2]) + w10 * Double(r0[i10 + 2]) + w01 * Double(r1[i00 + 2]) + w11 * Double(r1[i10 + 2])
            return (r, g, b)
        }

        // Use 256-bin histograms for O(N) outlier-resistant 85%-trimmed error so
        // live-scrolling text/cursors between captures cannot corrupt validation.
        var count = 0
        var histOpaque = [Int](repeating: 0, count: 256)
        var histGlass = [Int](repeating: 0, count: 256)
        var py = margin
        while py < boxH - margin {
            let isoRow = isoBase + (boxY + py) * isoStride
            let isoUp = isoBase + (boxY + py - step) * isoStride
            let isoDn = isoBase + (boxY + py + step) * isoStride
            let visRow = visBase + py * visStride
            let visUp = visBase + (py - step) * visStride
            let visDn = visBase + (py + step) * visStride
            let gy = winMinY + (Double(py) + 0.5) * invScale
            let bgV = (gy - bgMinY) * bgInvH
            if bgV >= 0.0 && bgV < 1.0 {
                let my = maskH > 0 ? min(maskH - 1, py * maskH / boxH) : 0
                var px = margin
                while px < boxW - margin {
                    let ix = (boxX + px) * 4
                    if isoRow[ix + 3] == 255 {
                        let ib = isoRow[ix], ig = isoRow[ix + 1], ir = isoRow[ix + 2]
                        let lx = (boxX + px - step) * 4
                        let rx = (boxX + px + step) * 4
                        let flat =
                            isoRow[lx + 3] == 255 && isoRow[rx + 3] == 255 &&
                            isoUp[ix + 3] == 255 && isoDn[ix + 3] == 255 &&
                            abs(Int(isoRow[lx]) - Int(ib)) <= 2 && abs(Int(isoRow[lx + 1]) - Int(ig)) <= 2 && abs(Int(isoRow[lx + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoRow[rx]) - Int(ib)) <= 2 && abs(Int(isoRow[rx + 1]) - Int(ig)) <= 2 && abs(Int(isoRow[rx + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoUp[ix]) - Int(ib)) <= 2 && abs(Int(isoUp[ix + 1]) - Int(ig)) <= 2 && abs(Int(isoUp[ix + 2]) - Int(ir)) <= 2 &&
                            abs(Int(isoDn[ix]) - Int(ib)) <= 2 && abs(Int(isoDn[ix + 1]) - Int(ig)) <= 2 && abs(Int(isoDn[ix + 2]) - Int(ir)) <= 2
                        if flat {
                            let key = ((Int(ir) >> 3) << 10) | ((Int(ig) >> 3) << 5) | (Int(ib) >> 3)
                            let entry = Self.readLookup(lutRaw, stride: lutStride, isHalf: lutIsHalf, key: key)
                            if entry.transmission > 0 {
                                let inMask: Bool
                                if let maskBase, maskW > 0, maskH > 0 {
                                    let mx = min(maskW - 1, px * maskW / boxW)
                                    inMask = maskBase[my * maskStride + mx * 4 + 3] >= 128
                                } else {
                                    inMask = true
                                }
                                let vx = px * 4
                                if inMask && visRow[vx + 3] == 255 {
                                    let vbu = visRow[vx], vgu = visRow[vx + 1], vru = visRow[vx + 2]
                                    let vlx = (px - step) * 4
                                    let vrx = (px + step) * 4
                                    let visSmooth =
                                        visRow[vlx + 3] == 255 && visRow[vrx + 3] == 255 &&
                                        visUp[vx + 3] == 255 && visDn[vx + 3] == 255 &&
                                        abs(Int(visRow[vlx]) - Int(vbu)) <= 12 && abs(Int(visRow[vlx + 1]) - Int(vgu)) <= 12 && abs(Int(visRow[vlx + 2]) - Int(vru)) <= 12 &&
                                        abs(Int(visRow[vrx]) - Int(vbu)) <= 12 && abs(Int(visRow[vrx + 1]) - Int(vgu)) <= 12 && abs(Int(visRow[vrx + 2]) - Int(vru)) <= 12 &&
                                        abs(Int(visUp[vx]) - Int(vbu)) <= 12 && abs(Int(visUp[vx + 1]) - Int(vgu)) <= 12 && abs(Int(visUp[vx + 2]) - Int(vru)) <= 12 &&
                                        abs(Int(visDn[vx]) - Int(vbu)) <= 12 && abs(Int(visDn[vx + 1]) - Int(vgu)) <= 12 && abs(Int(visDn[vx + 2]) - Int(vru)) <= 12
                                    if visSmooth {
                                        let gx = winMinX + (Double(px) + 0.5) * invScale
                                        let bgU = (gx - bgMinX) * bgInvW
                                        if bgU >= 0.0 && bgU < 1.0 {
                                            let vb = Double(vbu), vg = Double(vgu), vr = Double(vru)
                                            let (br, bg, bb) = sampleBG(bgU, bgV)
                                            let pr = min(255.0, max(0.0, Double(ir) + entry.biasR + entry.transmission * br))
                                            let pg = min(255.0, max(0.0, Double(ig) + entry.biasG + entry.transmission * bg))
                                            let pb = min(255.0, max(0.0, Double(ib) + entry.biasB + entry.transmission * bb))
                                            let eo = (abs(vr - Double(ir)) + abs(vg - Double(ig)) + abs(vb - Double(ib))) / 3.0
                                            let eg = (abs(vr - pr) + abs(vg - pg) + abs(vb - pb)) / 3.0
                                            histOpaque[min(255, max(0, Int(eo.rounded())))] += 1
                                            histGlass[min(255, max(0, Int(eg.rounded())))] += 1
                                            count += 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                    px += step
                }
            }
            py += step
        }
        guard count >= 32 else { return nil }
        func trimmedStats(_ hist: [Int], total: Int) -> (mean85: Double, p85: Double) {
            let keep = max(1, (total * 85 + 99) / 100)
            var seen = 0, sum = 0, p85 = 0
            for bin in 0..<256 {
                let c = hist[bin]
                if c == 0 { continue }
                let take = min(c, keep - seen)
                if take > 0 {
                    sum += take * bin
                    seen += take
                    p85 = bin
                    if seen >= keep { break }
                }
            }
            return (Double(sum) / Double(seen), Double(p85))
        }
        let opq = trimmedStats(histOpaque, total: count)
        let gls = trimmedStats(histGlass, total: count)
        return Evaluation(samples: count, maeOpaque: opq.mean85,
                          maeGlass: gls.mean85, p85Glass: gls.p85)
    }

    /// Verify that a fresh isolated capture still exposes the same flat RGB5
    /// material keys inside this fit's mask when no on-screen reference could
    /// be captured (e.g., window temporarily touching the menu bar or screen edge).
    func matchesIsolated(_ isolated: CapturedFrame) -> Bool {
        guard !isolated.isTemplate else { return false }
        let isoBuf = isolated.pixelBuffer
        let box = isolated.windowRect
        let lutFmt = CVPixelBufferGetPixelFormatType(lookup)
        let lutIsHalf = lutFmt == kCVPixelFormatType_64RGBAHalf
        guard CVPixelBufferGetPixelFormatType(isoBuf) == kCVPixelFormatType_32BGRA,
              (lutIsHalf || lutFmt == kCVPixelFormatType_32BGRA),
              CVPixelBufferGetWidth(lookup) == 256, CVPixelBufferGetHeight(lookup) == 128,
              let boxX = Int(exactly: box.origin.x), let boxY = Int(exactly: box.origin.y),
              let boxW = Int(exactly: box.size.width), let boxH = Int(exactly: box.size.height),
              boxX >= 0, boxY >= 0, boxW >= 16, boxH >= 16,
              boxX + boxW <= CVPixelBufferGetWidth(isoBuf),
              boxY + boxH <= CVPixelBufferGetHeight(isoBuf) else { return false }
        let step = min(6, max(2, Int((min(Double(boxW), Double(boxH)) / 220.0).rounded())))
        let margin = max(step, min(min(boxW, boxH) / 10, 8))
        guard boxW - 2 * margin >= step * 4, boxH - 2 * margin >= step * 4 else { return false }

        guard CVPixelBufferLockBaseAddress(isoBuf, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(isoBuf, .readOnly) }
        guard CVPixelBufferLockBaseAddress(lookup, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(lookup, .readOnly) }
        var lockedMask = false
        if let mask {
            guard CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return false }
            lockedMask = true
        }
        defer { if lockedMask, let mask { CVPixelBufferUnlockBaseAddress(mask, .readOnly) } }

        guard let isoBase = CVPixelBufferGetBaseAddress(isoBuf)?.assumingMemoryBound(to: UInt8.self),
              let lutRaw = CVPixelBufferGetBaseAddress(lookup) else { return false }
        let maskBase = mask.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
        let maskW = mask.map { CVPixelBufferGetWidth($0) } ?? 0
        let maskH = mask.map { CVPixelBufferGetHeight($0) } ?? 0
        let maskStride = mask.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let isoStride = CVPixelBufferGetBytesPerRow(isoBuf)
        let lutStride = CVPixelBufferGetBytesPerRow(lookup)

        var totalInterior = 0, matched = 0
        var py = margin
        while py < boxH - margin {
            let isoRow = isoBase + (boxY + py) * isoStride
            let my = maskH > 0 ? min(maskH - 1, py * maskH / boxH) : 0
            var px = margin
            while px < boxW - margin {
                totalInterior += 1
                let ix = (boxX + px) * 4
                if isoRow[ix + 3] == 255 {
                    let key = ((Int(isoRow[ix + 2]) >> 3) << 10) | ((Int(isoRow[ix + 1]) >> 3) << 5) | (Int(isoRow[ix]) >> 3)
                    if Self.readLookup(lutRaw, stride: lutStride, isHalf: lutIsHalf, key: key).transmission > 0 {
                        let inMask: Bool
                        if let maskBase, maskW > 0, maskH > 0 {
                            let mx = min(maskW - 1, px * maskW / boxW)
                            inMask = maskBase[my * maskStride + mx * 4 + 3] >= 128
                        } else {
                            inMask = true
                        }
                        if inMask { matched += 1 }
                    }
                }
                px += step
            }
            py += step
        }
        guard totalInterior > 0, matched >= 48 else { return false }
        return Double(matched) / Double(totalInterior) >= max(0.01, coverage * 0.4)
    }

    /// Combine fresh estimation with validated reuse of a prior in-RAM fit for
    /// the same window so opacity stays consistent across successive drags over
    /// both varied and uniform backgrounds while immediately adapting to real
    /// material changes (or evicting if the window became opaque).
    static func resolve(isolated: CapturedFrame, visible: CVPixelBuffer?,
                        background: BackdropSample?, windowFrame: CGRect,
                        cached: GlassFit?) -> Resolution {
        guard let background else {
            return Resolution(fit: nil, shouldCache: false, evictCache: false)
        }
        guard let visible else {
            if let cached, cached.matchesIsolated(isolated) {
                return Resolution(fit: cached, shouldCache: false, evictCache: false)
            }
            return Resolution(fit: nil, shouldCache: false, evictCache: cached != nil)
        }

        let fresh = estimate(isolated: isolated, visible: visible, background: background, windowFrame: windowFrame)
        let cachedEval = cached?.evaluate(isolated: isolated, visible: visible, background: background, windowFrame: windowFrame)

        if let fresh {
            guard let cached, let ce = cachedEval,
                  let fe = fresh.evaluate(isolated: isolated, visible: visible, background: background, windowFrame: windowFrame) else {
                return Resolution(fit: fresh, shouldCache: true, evictCache: false)
            }
            let cachedStillAccurate = !ce.isContradicted &&
                ce.maeGlass <= max(4.0, fe.maeGlass * 1.15) &&
                ce.maeGlass <= fe.maeGlass + 1.5
            let freshMeaningfullyBetter = fresh.quality > cached.quality * 1.35 ||
                fresh.coverage > cached.coverage * 1.25
            if cachedStillAccurate && !freshMeaningfullyBetter {
                return Resolution(fit: cached, shouldCache: false, evictCache: false)
            }
            return Resolution(fit: fresh, shouldCache: true, evictCache: false)
        }

        guard let cached else {
            return Resolution(fit: nil, shouldCache: false, evictCache: false)
        }
        if let ce = cachedEval {
            if ce.isConfirmed || ce.isAmbiguousCrossover {
                return Resolution(fit: cached, shouldCache: false, evictCache: false)
            }
            if ce.isOpaqueContradiction {
                return Resolution(fit: nil, shouldCache: false, evictCache: true)
            }
        }
        // Inconclusive visible diff (e.g. heavy live scrolling between captures):
        // keep a verified fit as long as the isolated surface still matches its key.
        if cached.matchesIsolated(isolated) {
            return Resolution(fit: cached, shouldCache: false, evictCache: false)
        }
        return Resolution(fit: nil, shouldCache: false, evictCache: true)
    }

    /// Fast pre-check so clearly opaque windows (zero flat interior difference
    /// between `isolated` and `visible`) skip building multiple blur pyramid levels.
    private static func hasFlatDifference(isolated: CapturedFrame, visible: CVPixelBuffer) -> Bool {
        guard !isolated.isTemplate else { return false }
        let isoBuf = isolated.pixelBuffer
        let box = isolated.windowRect
        guard CVPixelBufferGetPixelFormatType(isoBuf) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(visible) == kCVPixelFormatType_32BGRA,
              let boxX = Int(exactly: box.origin.x), let boxY = Int(exactly: box.origin.y),
              let boxW = Int(exactly: box.size.width), let boxH = Int(exactly: box.size.height),
              boxX >= 0, boxY >= 0, boxW >= 16, boxH >= 16,
              boxX + boxW <= CVPixelBufferGetWidth(isoBuf),
              boxY + boxH <= CVPixelBufferGetHeight(isoBuf),
              CVPixelBufferGetWidth(visible) == boxW,
              CVPixelBufferGetHeight(visible) == boxH,
              CVPixelBufferLockBaseAddress(isoBuf, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(isoBuf, .readOnly) }
        guard CVPixelBufferLockBaseAddress(visible, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(visible, .readOnly) }
        guard let isoBase = CVPixelBufferGetBaseAddress(isoBuf)?.assumingMemoryBound(to: UInt8.self),
              let visBase = CVPixelBufferGetBaseAddress(visible)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let isoStride = CVPixelBufferGetBytesPerRow(isoBuf)
        let visStride = CVPixelBufferGetBytesPerRow(visible)
        let step = max(6, min(16, min(boxW, boxH) / 60))
        var diffs = 0
        var py = step
        while py < boxH - step {
            let ir = isoBase + (boxY + py) * isoStride
            let vr = visBase + py * visStride
            var px = step
            while px < boxW - step {
                let ix = (boxX + px) * 4, vx = px * 4
                if ir[ix + 3] == 255 && vr[vx + 3] == 255 {
                    if max(abs(Int(vr[vx]) - Int(ir[ix])),
                           max(abs(Int(vr[vx + 1]) - Int(ir[ix + 1])),
                               abs(Int(vr[vx + 2]) - Int(ir[ix + 2])))) >= 3 {
                        diffs += 1
                        if diffs >= 24 { return true }
                    }
                }
                px += step
            }
            py += step
        }
        return false
    }

    /// Calibrate across the 3 physical blur scales (`crisp`, `fine`, `wide`) from
    /// the initial Retina plate(s), picking whichever blur radius best predicts the
    /// real on-screen pixels (e.g. `.fine` for Terminal over text, `.wide` for
    /// frosted NSVisualEffectView), while preserving validated cached fits across drags.
    static func resolveBest(isolated: CapturedFrame, visible: CVPixelBuffer?,
                            plates: [BackdropSample], windowFrame: CGRect,
                            cached: GlassFit?) -> (resolution: Resolution, diffuse: BackdropSample?) {
        guard !plates.isEmpty else {
            return (Resolution(fit: nil, shouldCache: false, evictCache: false), nil)
        }
        guard let visible else {
            if let cached, cached.matchesIsolated(isolated),
               let bg = DiffuseFeed.fromPlates(plates, blur: cached.blur) {
                return (Resolution(fit: cached, shouldCache: false, evictCache: false), bg)
            }
            return (Resolution(fit: nil, shouldCache: false, evictCache: cached != nil), nil)
        }

        // Fast exit for opaque windows when no cache entry needs validation.
        if cached == nil && !hasFlatDifference(isolated: isolated, visible: visible) {
            return (Resolution(fit: nil, shouldCache: false, evictCache: false), nil)
        }

        var backgrounds: [DiffuseBlur: BackdropSample] = [:]
        var bestFresh: (fit: GlassFit, diffuse: BackdropSample)?
        for style in DiffuseBlur.allCases {
            guard let bg = DiffuseFeed.fromPlates(plates, blur: style) else { continue }
            backgrounds[style] = bg
            guard let candidate = estimate(isolated: isolated, visible: visible,
                                           background: bg, windowFrame: windowFrame, blur: style) else { continue }
            if let current = bestFresh {
                let clearlyLowerMAE = candidate.fitMAE + 0.06 < current.fit.fitMAE
                let tiedMAEBetterQuality = abs(candidate.fitMAE - current.fit.fitMAE) <= 0.06 &&
                    candidate.quality > current.fit.quality
                if clearlyLowerMAE || tiedMAEBetterQuality {
                    bestFresh = (candidate, bg)
                }
            } else {
                bestFresh = (candidate, bg)
            }
        }

        let cachedBG = cached.flatMap { backgrounds[$0.blur] ?? DiffuseFeed.fromPlates(plates, blur: $0.blur) }
        let cachedEval: Evaluation?
        if let cached, let cachedBG {
            cachedEval = cached.evaluate(isolated: isolated, visible: visible,
                                         background: cachedBG, windowFrame: windowFrame)
        } else {
            cachedEval = nil
        }

        if let fresh = bestFresh {
            guard let cached, let cachedBG, let ce = cachedEval,
                  let fe = fresh.fit.evaluate(isolated: isolated, visible: visible,
                                              background: fresh.diffuse, windowFrame: windowFrame) else {
                return (Resolution(fit: fresh.fit, shouldCache: true, evictCache: false), fresh.diffuse)
            }
            let betterBlurScale = fresh.fit.blur != cached.blur && fe.maeGlass + 0.15 < ce.maeGlass
            let cachedStillAccurate = !ce.isContradicted &&
                ce.maeGlass <= max(4.0, fe.maeGlass * 1.15) &&
                ce.maeGlass <= fe.maeGlass + 1.2
            let freshMeaningfullyBetter = betterBlurScale ||
                fresh.fit.quality > cached.quality * 1.35 ||
                fresh.fit.coverage > cached.coverage * 1.25
            if cachedStillAccurate && !freshMeaningfullyBetter {
                return (Resolution(fit: cached, shouldCache: false, evictCache: false), cachedBG)
            }
            return (Resolution(fit: fresh.fit, shouldCache: true, evictCache: false), fresh.diffuse)
        }

        guard let cached, let cachedBG else {
            return (Resolution(fit: nil, shouldCache: false, evictCache: cached != nil), nil)
        }
        if let ce = cachedEval {
            if ce.isConfirmed || ce.isAmbiguousCrossover {
                return (Resolution(fit: cached, shouldCache: false, evictCache: false), cachedBG)
            }
            if ce.isOpaqueContradiction {
                return (Resolution(fit: nil, shouldCache: false, evictCache: true), nil)
            }
        }
        if cached.matchesIsolated(isolated) {
            return (Resolution(fit: cached, shouldCache: false, evictCache: false), cachedBG)
        }
        return (Resolution(fit: nil, shouldCache: false, evictCache: true), nil)
    }
}
