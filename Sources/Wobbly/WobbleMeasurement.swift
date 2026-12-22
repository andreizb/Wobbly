// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum DragFailureStage: Int, Sendable {
    case none = 0
    case captureFailed = 1
    case backdropUnavailable = 2
    case windowChangedBeforeAttach = 3
    case rendererAttachFailed = 4
    case overlayUnavailable = 5
    case presentTimeout = 6
    case stallTimeout = 7
    case cancelled = 8
}

struct WobbleMeasurement {
    var start: Double?
    var ready: Double?
    var shadow = false
    var plateMasked = false
    var failureStage: DragFailureStage = .none
    var referenceRequested = false
    var reference = false
    var referenceStage = 0
    var visibleAt: Double?
    var predicted = false
    var estimatedMaterial = 0.0
    var liveFrames = 0
    var plateFrames = 0
    var diffuseFrames = 0
    private var intervals: [Double] = []
    var alternate = false
    var translucent: Double = -1
    private(set) var first: Double?
    private(set) var last: Double?
    private(set) var firstWarp: Double?
    private(set) var presented = 0
    private(set) var deformed = 0
    private(set) var peak: Float = 0

    mutating func record(_ time: Double, warp: Float) {
        guard let start, time >= start, time.isFinite, time > 0, warp.isFinite, warp >= 0 else { return }
        if let last, time > last, intervals.count < 8192 { intervals.append((time - last) * 1000) }
        first = min(first ?? time, time)
        last = max(last ?? time, time)
        presented += 1
        if warp > 0.5 {
            firstWarp = min(firstWarp ?? time, time)
            deformed += 1
            peak = max(peak, warp)
        }
    }

    func milliseconds(_ timestamp: Double?) -> Double {
        guard let timestamp, let start else { return -1 }
        return max(0, timestamp - start) * 1000
    }

    var report: [String: Double] {
        let sorted = intervals.sorted()
        let p95 = sorted.isEmpty ? -1 : sorted[Int(ceil(0.95 * Double(sorted.count))) - 1]
        return [
            "build": 46,
            "plateMasked": plateMasked ? 1 : 0,
            "failureStage": Double(failureStage.rawValue),
            "referenceStage": Double(referenceStage),
            "predictedPickup": predicted ? 1 : 0,
            "estimatedMaterial": estimatedMaterial,
            "referenceRequested": referenceRequested ? 1 : 0,
            "appearanceReference": reference ? 1 : 0,
            "registeredMS": milliseconds(visibleAt),
            "liveFrames": Double(liveFrames),
            "plateFrames": Double(plateFrames),
            "diffuseFrames": Double(diffuseFrames),
            "p95FrameGapMS": p95,
            "maxFrameGapMS": sorted.last ?? -1,
            "alternateAlpha": alternate ? 1 : 0,
            "presented": Double(presented),
            "deformed": Double(deformed),
            "peakWarp": Double(peak),
            "captureReadyMS": milliseconds(ready),
            "firstFrameMS": milliseconds(first),
            "firstWarpMS": milliseconds(firstWarp),
            "translucentPercent": translucent,
            "capturedShadow": shadow ? 1 : 0,
            "nativeFallback": deformed == 0 ? 1 : 0
        ]
    }

    var summary: String {
        if deformed > 0 {
            return String(format: "Last drag  ·  %d bent frames  ·  %.1f pt", deformed, Double(peak))
        }
        if failureStage != .none {
            return "Last drag  ·  Fallback (\(failureStage.rawValue))"
        }
        return ready == nil ? "Last drag  ·  Capture unavailable" : "Last drag  ·  No visible deformation"
    }
}
