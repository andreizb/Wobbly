// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Timing summary of a single continuous drag. Native changes are observations
/// of WindowServer, not timestamps of physical presentation.
struct DragTrace {
    enum Mode: String, CaseIterable {
        case native = "Native", animated = "Wobbly", chord = "Fn + Control"
    }

    struct Stats {
        var count = 0
        var firstMS: Double?
        var medianMS: Double?
        var p95MS: Double?
        var worstMS: Double?
        var jitterMS: Double?
        var crossingMS: Double?
    }

    struct Report {
        let mode: Mode
        let motion: Stats
        let presentation: Stats
        let dropError: CGFloat?
        let displays: Int
        let releasedModifiers: Bool
        let peakWarp: Float?
        let peakAfterModifiers: Float?
        let firstWarpMS: Double?
        let capped: Bool
        let movedAfterRelease: CGFloat?

        private func number(_ value: Double?) -> String {
            value.map { String(format: "%.2f", $0) } ?? "—"
        }

        var lines: [String] {
            var rows = [mode.rawValue + " · \(displays) display(s)" + (capped ? " · truncated" : "")]
            func append(_ name: String, _ s: Stats) {
                rows.append("\(name) · \(s.count) samples · first \(number(s.firstMS)) ms")
                if let gap = s.crossingMS { rows.append("Longest display handoff · \(number(gap)) ms") }
                rows.append("Interval ms · median \(number(s.medianMS)) · p95 \(number(s.p95MS)) · max \(number(s.worstMS)) · SD \(number(s.jitterMS))")
            }
            append("Window motion", motion)
            if mode != .native {
                append("Metal", presentation)
                if presentation.count == 0 { rows.append("No overlay presentation during drag") }
                rows.append("First warp ≥ 1 pt · \(number(firstWarpMS)) ms · peak \(number(peakWarp.map(Double.init))) pt")
                if mode == .chord {
                    rows.append("Peak after modifier release · \(number(peakAfterModifiers.map(Double.init))) pt")
                }
            }
            if displays < 2 { rows.append("Single display only") }
            if mode == .chord && !releasedModifiers { rows.append("No motion observed with both modifiers released") }
            rows.append("Drop error \(number(dropError.map(Double.init))) pt · travel after release \(number(movedAfterRelease.map(Double.init))) pt")
            return rows
        }
    }

    private struct Sample {
        let time: Double
        let display: CGRect
        var warp: Float = 0
        var afterModifiers = false
    }
    let mode: Mode
    let start: Double
    private var motion = [Sample]()
    private var presented = [Sample]()
    private var end: Double?
    private var requested: CGPoint?
    private var atRelease: CGPoint?
    private(set) var releasedModifiers = false
    private var capped = false
    private static let limit = 8192

    init(mode: Mode, start: Double) {
        self.mode = mode
        self.start = start
    }

    mutating func recordMotion(_ time: Double, screen: CGRect) {
        guard time >= start, end == nil else { return }
        guard motion.count < Self.limit else { capped = true; return }
        motion.append(Sample(time: time, display: screen))
    }

    mutating func recordPresented(_ time: Double, screen: CGRect, warp: Float = 0, afterModifiers: Bool = false) {
        guard time.isFinite, time > 0, time >= start else { return }
        guard presented.count < Self.limit else { capped = true; return }
        presented.append(Sample(time: time, display: screen, warp: warp, afterModifiers: afterModifiers))
    }

    mutating func releasedChordDuringDrag() { releasedModifiers = true }

    mutating func release(_ time: Double, target: CGPoint, observed: CGPoint?) {
        guard end == nil else { return }
        end = time
        requested = target
        atRelease = observed
    }

    private func stats(_ samples: [Sample]) -> Stats {
        let sorted = samples.filter { $0.time <= (end ?? .infinity) }.sorted { $0.time < $1.time }
        var result = Stats()
        var intervals = [Double]()
        var previous: Sample?
        for sample in sorted {
            if let last = previous {
                if sample.time == last.time { continue }
                if last.display == sample.display {
                    intervals.append((sample.time - last.time) * 1000)
                } else {
                    result.crossingMS = max(result.crossingMS ?? 0, (sample.time - last.time) * 1000)
                }
            } else {
                result.firstMS = (sample.time - start) * 1000
            }
            previous = sample
            result.count += 1
        }
        guard !intervals.isEmpty else { return result }
        intervals.sort()
        let n = intervals.count
        let mean = intervals.reduce(0, +) / Double(n)
        result.medianMS = (intervals[(n - 1) / 2] + intervals[n / 2]) / 2
        result.p95MS = intervals[Int(ceil(Double(n) * 0.95)) - 1]
        result.worstMS = intervals.last
        result.jitterMS = sqrt(intervals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n))
        return result
    }

    func report(final: CGPoint?) -> Report {
        func distance(_ point: CGPoint?) -> CGFloat? {
            guard let point, let final else { return nil }
            return hypot(final.x - point.x, final.y - point.y)
        }
        let screens = motion.filter { $0.time <= (end ?? .infinity) }.map(\.display)
        let shown = presented.filter { $0.time <= (end ?? .infinity) }
        let firstWarp = shown.filter { $0.warp >= 1 }.map(\.time).min()
        return Report(mode: mode, motion: stats(motion), presentation: stats(presented),
                      dropError: distance(requested), displays: Set(screens.map { [$0.minX, $0.minY] }).count,
                      releasedModifiers: releasedModifiers, peakWarp: shown.map(\.warp).max(),
                      peakAfterModifiers: shown.filter(\.afterModifiers).map(\.warp).max(),
                      firstWarpMS: firstWarp.map { ($0 - start) * 1000 },
                      capped: capped, movedAfterRelease: distance(atRelease))
    }
}
